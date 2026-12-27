import AppKit
import Foundation
import Vision
import CoreImage
import CoreText
import ImageIO

// A single optional initialization attempt. Uncached reading closes this
// gate, including when prepare's queued closure has not begun running yet.
final class OCRVisionPreparation: @unchecked Sendable {
    private let lock = NSLock()
    private let queue: DispatchQueue
    private let work: @Sendable (CommandRunner) -> Void
    private var decided = false
    private var runner: CommandRunner?

    init(queue: DispatchQueue = .global(qos: .utility),
         work: @escaping @Sendable (CommandRunner) -> Void = { LocalOCR.prepareVision(runner: $0) }) {
        self.queue = queue; self.work = work
    }

    func schedule() {
        lock.lock()
        guard !decided else { lock.unlock(); return }
        decided = true
        let runner = CommandRunner()
        self.runner = runner
        lock.unlock()
        queue.async { [weak self] in
            guard let self else { return }
            defer {
                self.lock.lock()
                if self.runner === runner { self.runner = nil }
                self.lock.unlock()
            }
            guard !runner.isCancelled else { return }
            self.work(runner)
        }
    }

    func cancel() {
        lock.lock()
        decided = true
        let runner = self.runner
        self.runner = nil
        lock.unlock()
        runner?.cancel()
    }
}

// The Vision request can outlive a cancelled job while the framework unwinds.
// Closing the mailbox under its write lock makes deleting the job directory safe
// without making a new page wait for that request to finish.
private final class OCRVisionMailbox: @unchecked Sendable {
    private let lock = NSLock()
    private let directory: URL
    private let runner = CommandRunner()
    private let parent: CommandRunner
    private var cancellation: UUID?
    private var closed = false

    init(directory: URL, parent: CommandRunner) {
        self.directory = directory; self.parent = parent
        cancellation = parent.addCancellationHandler { [runner] in runner.cancel() }
    }

    func start(image: CGImage, imageFile: URL,
               recognize: @escaping @Sendable (CGImage, URL, CommandRunner) -> [[String: Any]]?) {
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            guard !runner.isCancelled else { return }
            let hints = recognize(image, imageFile, runner)
            lock.lock(); defer { lock.unlock() }
            guard !closed, !runner.isCancelled, !parent.isCancelled else { return }
            if let data = try? JSONSerialization.data(withJSONObject: hints as Any? ?? NSNull(), options: [.fragmentsAllowed]) {
                try? data.write(to: directory.appendingPathComponent("hints.json"), options: .atomic)
            }
        }
    }

    func close() {
        lock.lock(); closed = true; lock.unlock()
        if let cancellation { parent.removeCancellationHandler(cancellation); self.cancellation = nil }
        runner.cancel()
    }
}

struct OCRBlock: Codable {
    let id: String
    let text: String
    let bounds: DialogueBounds
    var replacementPNG: Data? = nil
    var replacementAllowed: Bool? = nil
    var textStyle: String? = nil
    var layoutBounds: DialogueBounds? = nil
    var layoutRegions: [DialogueBounds]? = nil
    var vertical: Bool? = nil
    var fontSize: Double? = nil
    var uncertainFragments: [String]? = nil
    var readingOrder: Int? = nil
    // A draft flag or an embedded PNG cannot authorize erasure of open artwork.
    // This receipt exists only in the live job, bound to the exact checked bytes.
    fileprivate(set) var verifiedOpenPNG: Data? = nil
    private enum CodingKeys: String, CodingKey {
        case id, text, bounds, replacementPNG, replacementAllowed, textStyle, layoutBounds
        case layoutRegions, vertical, fontSize, uncertainFragments, readingOrder
    }

    static func validPatch(_ data: Data) -> Bool {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetType(source) as String? == "public.png",
              CGImageSourceGetStatus(source) == .statusComplete, CGImageSourceGetCount(source) == 1,
              CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary) != nil,
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete else { return false }
        return true
    }
    var translationKind: String? {
        let words = text.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }
        return textStyle != nil && words.count <= 4 && words.contains { (0x3040...0x30FF).contains($0.value) } ? "sound_effect" : nil
    }
    var readingHint: String? {
        guard translationKind == "sound_effect" else { return nil }
        let key = String(String.UnicodeScalarView(text.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }))
        let hints = ["じ": "凝视、盯着看", "じー": "凝视、盯着看", "じっ": "凝视、盯着看", "じーっ": "凝视、盯着看",
                     "ドキ": "心跳", "ドキドキ": "心跳加速", "ざわ": "人群骚动", "ザワ": "人群骚动"]
        return hints[key]
    }
}
enum OCRReview: String, Codable {
    case complete, unavailable
}

struct OCRRegionCounts: Codable {
    let detected: Int
    let recovered: Int
    let supplemented: Int
    let grouped: Int
    let excluded: [String: Int]

    var diagnosticState: [String: Any] {
        ["detected": detected, "recovered": recovered, "supplemented": supplemented,
         "grouped": grouped, "excluded": excluded]
    }
}

struct OCRStageTimings: Codable {
    let detection: Double
    let recognition: Double
    let verification: Double
    let visionWait: Double
    var patchWait: Double? = nil
}

struct OCRPage: Codable {
    var blocks: [OCRBlock]
    var skippedCount: Int
    let elapsed: Double
    var textOnly: Bool? = nil
    var review: OCRReview = .complete
    var stages: OCRStageTimings? = nil
    var regions: OCRRegionCounts? = nil
    // Only present on a reviewed opening group, never on a whole-page result.
    var pendingRegions: Int? = nil
    var skippedBlocks: [OCRBlock]? = nil

    // Unreadable regions are editable locally, never part of a provider request.
    var correctionBlocks: [OCRBlock] {
        guard let skippedBlocks, !skippedBlocks.isEmpty else { return blocks }
        return (blocks + skippedBlocks).sorted { ($0.readingOrder ?? .max) < ($1.readingOrder ?? .max) }
    }

    func excludingReaderTitle(in size: CGSize, topInset: CGFloat) -> OCRPage {
        guard topInset > 0 else { return self }
        // Only the title next to the window buttons can be mistaken for
        // dialogue. Keep adjacent page text and anything crossing the bar.
        func isTitle(_ block: OCRBlock) -> Bool {
            guard let box = block.bounds.rect(in: size) else { return false }
            return box.minX >= 50 && box.maxX <= 220 && box.maxY <= topInset
        }
        var page = self
        page.blocks.removeAll(where: isTitle)
        if let skipped = page.skippedBlocks {
            page.skippedBlocks = skipped.filter { !isTitle($0) }
            page.skippedCount = max(0, page.skippedCount - skipped.filter(isTitle).count)
        }
        return page
    }

    func hasSameText(as other: OCRPage) -> Bool {
        review == other.review && blocks.count == other.blocks.count
            && zip(blocks, other.blocks).allSatisfy { a, b in
                a.id == b.id && a.text == b.text && a.uncertainFragments == b.uncertainFragments
                    && a.translationKind == b.translationKind
            }
    }

    // closed.json may also supply a saved correction's mask. open.json only
    // authorizes recognized regions that passed the worker's overlap checks.
    mutating func attachPatches(closed: [String: String], open: [String: String]) -> Bool {
        guard pendingRegions == nil, textOnly != true else { return false }
        var changed = false
        func attach(_ block: inout OCRBlock, skipped: Bool) {
            let artwork = block.textStyle != nil
            if artwork {
                guard !skipped, block.verifiedOpenPNG == nil else { return }
            } else if block.replacementAllowed == true { return }
            guard let encoded = (artwork ? open : closed)[block.id],
                  let png = Data(base64Encoded: encoded), OCRBlock.validPatch(png) else { return }
            block.replacementPNG = png
            block.replacementAllowed = true
            if artwork { block.verifiedOpenPNG = png }
            changed = true
        }
        for index in blocks.indices { attach(&blocks[index], skipped: false) }
        if !closed.isEmpty, let indices = skippedBlocks?.indices {
            for index in indices { attach(&skippedBlocks![index], skipped: true) }
        }
        return changed
    }
}

// A job can receive both files in one wake-up. The worker atomically replaces
// each file, so ignore unchanged snapshots on unrelated events and timer ticks.
private struct OCRPatchFile {
    let url: URL
    private var revision: (ino_t, off_t)?
    init(_ url: URL) { self.url = url }

    mutating func updates() -> [String: String] {
        guard let file = try? FileHandle(forReadingFrom: url) else { return [:] }
        defer { try? file.close() }
        var info = stat()
        guard fstat(file.fileDescriptor, &info) == 0 else { return [:] }
        let current = (info.st_ino, info.st_size)
        if let revision, revision == current { return [:] }
        guard let data = try? file.readToEnd() else { return [:] }
        revision = current
        return (try? JSONDecoder().decode([String: String].self, from: data)) ?? [:]
    }
}

// Python atomically renames each message into the job directory. Wake on those
// changes, with a timed check for a stalled worker, missed event or cancellation.
private final class JobChanges {
    private let signal = DispatchSemaphore(value: 0)
    private let source: DispatchSourceFileSystemObject?

    init(_ directory: URL) {
        let fd = open(directory.path, O_EVTONLY | O_CLOEXEC)
        guard fd >= 0 else { source = nil; return }
        let watcher = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: .write,
                                                               queue: .global(qos: .userInitiated))
        watcher.setEventHandler { [signal] in signal.signal() }
        watcher.setCancelHandler { close(fd) }
        source = watcher
        watcher.resume()
    }

    func wait() {
        _ = signal.wait(timeout: .now() + (source == nil ? 0.025 : 0.1))
    }

    deinit { source?.cancel() }
}

// The serial worker keeps its local models warm between pages. Cancellation and
// progress use per-job files, so no stale result can be consumed by a newer job.
final class LocalOCR: @unchecked Sendable {
    private let serial = NSLock()
    private let visionPreparation: OCRVisionPreparation
    private let visionHints: @Sendable (CGImage, URL, CommandRunner) -> [[String: Any]]?
    private let root: URL
    private let script: URL
    private let recentLock = NSLock()
    private var recent = RecentPages<String, OCRPage>()
    private var process: Process?
    private var input: FileHandle?
    private var runtime: URL?
    private var log: FileHandle?
    private var deferredPatchesDigest: String?
    static let engineVersion = "nar-small-81ff4f3-2"
    private static let readerFolder = "models/nar-small-81ff4f3/"
    private static let package = readerFolder + "coreml/mangaocr_nar_small_fp16.mlpackage/"
    static let componentPaths = [
        readerFolder + "nar_vocabulary_6817.json", package + "Manifest.json",
        package + "Data/com.apple.CoreML/model.mlmodel", package + "Data/com.apple.CoreML/weights/weight.bin",
        "ctd-0.2.5/comic_text_detector/inference.py", "models/comictextdetector.pt", "models/big-lama.pt"
    ]
    static func componentsInstalled(at root: URL) -> Bool {
        let files = FileManager.default
        func readableFile(_ file: URL) -> Bool {
            guard let values = try? file.resolvingSymlinksInPath().resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .isReadableKey]) else { return false }
            return values.isRegularFile == true && values.isReadable == true && (values.fileSize ?? 0) > 0
        }
        let python = root.appendingPathComponent("venv/bin/python")
        return files.isExecutableFile(atPath: python.path) && readableFile(python)
            && componentPaths.allSatisfy { readableFile(root.appendingPathComponent($0)) }
    }

    static func verificationPending(at root: URL) -> Bool {
        FileManager.default.fileExists(atPath: root.appendingPathComponent(".reader-verification-failed").path)
    }

    init(support: URL, resources: URL, engineRoot: URL? = nil,
         visionPreparation: OCRVisionPreparation? = nil,
         visionHints: (@Sendable (CGImage, CommandRunner) -> [[String: Any]]?)? = nil,
         visionFileHints: (@Sendable (CGImage, URL, CommandRunner) -> [[String: Any]]?)? = nil) throws {
        let helper = Self.visionHelperURL(resources: resources)
        self.visionPreparation = visionPreparation ?? OCRVisionPreparation {
            LocalOCR.prepareVision(runner: $0, helperURL: helper)
        }
        if let visionFileHints {
            self.visionHints = visionFileHints
        } else if let visionHints {
            self.visionHints = { image, _, runner in visionHints(image, runner) }
        } else {
            self.visionHints = { image, file, runner in
                LocalOCR.textHints(in: image, runner: runner, helperURL: helper, imageFile: file)
            }
        }
        root = engineRoot ?? support.appendingPathComponent("OCR")
        script = resources.appendingPathComponent("ocr_worker.py")
    }
    deinit { shutdown() }

    func shutdown() {
        visionPreparation.cancel()
        serial.lock(); defer { serial.unlock() }
        stopProcess(); cleanup()
    }

    private func start(preparing: Bool = false) throws {
        // A cancelled repair can leave all model paths present, even with
        // a previously warmed worker. Do not use them until verification ends.
        guard !Self.verificationPending(at: root) else {
            throw AppError.configuration("识字验证未完成，请在「设置」中修复组件。")
        }
        if process?.isRunning == true { return }
        let python = root.appendingPathComponent("venv/bin/python")
        guard Self.componentsInstalled(at: root) else {
            throw AppError.configuration("请在「设置」中安装识字组件。")
        }
        cleanup()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("shiori-ocr-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        runtime = directory
        let logURL = directory.appendingPathComponent("worker.log")
        FileManager.default.createFile(atPath: logURL.path, contents: nil)
        log = try FileHandle(forWritingTo: logURL)
        let child = Process(), pipe = Pipe()
        child.executableURL = python
        child.arguments = ["-u", script.path, root.path, directory.path] + (preparing ? ["--prepare-reader"] : [])
        child.environment = CommandRunner.environment()
        child.standardInput = pipe; child.standardOutput = FileHandle.nullDevice; child.standardError = log
        // A missing/broken worker must become a recoverable job error, never a
        // SIGPIPE that terminates the menu-bar app on the next write.
        guard fcntl(pipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else {
            throw AppError.message("无法连接本地识字组件，请重试。")
        }
        try child.run(); process = child; input = pipe.fileHandleForWriting
    }

    private func stopProcess() {
        guard let child = process, child.isRunning else { return }
        child.terminate()
        let deadline = Date().addingTimeInterval(1)
        while child.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
        if child.isRunning { kill(child.processIdentifier, SIGKILL) }
        child.waitUntilExit()
    }

    private func cleanup() {
        try? input?.close(); input = nil
        try? log?.close(); log = nil
        if let runtime { try? FileManager.default.removeItem(at: runtime) }
        runtime = nil; process = nil; deferredPatchesDigest = nil
    }

    // Use the small built-in Japanese sample once, alongside worker startup.
    // A real request cancels this attempt without waiting for it to unwind.
    // Never put a dummy detector page in front of the reader's first job.
    func prepare(prepareVision: Bool = true) throws {
        try serial.withLock { try start(preparing: true) }
        if prepareVision { visionPreparation.schedule() }
    }

    private func send(_ message: [String: Any]) throws {
        var request = try JSONSerialization.data(withJSONObject: message)
        request.append(10)
        try input!.write(contentsOf: request)
    }

    // The UI can read recent geometry without waiting for the active page.
    func recentRecognition(for page: CapturedPage) -> OCRPage? {
        recentLock.withLock { recent.lookup(page.digest) }
    }

    // A selected region is already localized. Running page detection on this
    // small crop can drop an entire text column; decode the complete crop once.
    func recognizeBubble(page: CapturedPage, runner: CommandRunner) throws -> String {
        serial.lock(); defer { serial.unlock() }
        try runner.checkCancellation()
        visionPreparation.cancel()
        try start()
        let job = runtime!.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: job, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: job) }
        let changes = JobChanges(job)
        try page.encoded(.png).write(to: job.appendingPathComponent("page.png"))
        do { try send(["directory": job.path, "kind": "bubble"]) }
        catch {
            stopProcess(); cleanup()
            try runner.checkCancellation()
            throw AppError.message("本地识字连接已断开，请重试。")
        }
        let cancelJob = runner.addCancellationHandler {
            try? Data().write(to: job.appendingPathComponent("cancel"), options: .atomic)
        }
        defer { runner.removeCancellationHandler(cancelJob) }
        struct State: Decodable { let phase: String; var text: String?; var message: String? }
        let deadline = Date().addingTimeInterval(45)
        var cancelStart: Date?
        while Date() < deadline {
            if runner.isCancelled, cancelStart == nil { cancelStart = Date() }
            if let start = cancelStart, Date().timeIntervalSince(start) > 3 {
                stopProcess(); cleanup(); throw CancellationError()
            }
            guard process?.isRunning == true else {
                cleanup(); try runner.checkCancellation()
                throw AppError.message("本地识字未能启动，请重新打开助手。")
            }
            if let data = try? Data(contentsOf: job.appendingPathComponent("state.json")),
               let state = try? JSONDecoder().decode(State.self, from: data) {
                switch state.phase {
                case "cancelled": throw CancellationError()
                case "error":
                    try runner.checkCancellation()
                    throw AppError.message(state.message ?? "没能读出文字，可以直接修改原文。")
                case "done":
                    try runner.checkCancellation()
                    guard let text = state.text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else {
                        throw AppError.message("没能读出文字，可以直接修改原文。")
                    }
                    return text
                default: break
                }
            }
            changes.wait()
        }
        stopProcess(); cleanup()
        throw AppError.message("这个气泡识字超时，请重试。")
    }

    // An opted-in reader may first receive a verified subset. A patch update
    // reuses the exact whole-page text. Only the final snapshot can populate
    // the recognition cache or authorize deferred repairs.
    func recognize(page: CapturedPage, runner: CommandRunner, force: Bool = false,
                   makePatches: Bool = true, earlyTranslation: Bool = false, detectionScope: String? = nil,
                   progress: (String) -> Void,
                   onTextReady: ((OCRPage) -> Void)? = nil) throws -> OCRPage {
        serial.lock(); defer { serial.unlock() }
        try runner.checkCancellation()
        if !force, let result = recentRecognition(for: page), !makePatches || result.textOnly != true {
            onTextReady?(result)
            try runner.checkCancellation()
            return result
        }
        visionPreparation.cancel()
        try start()
        let patchOnly = !force && makePatches && deferredPatchesDigest == page.digest
        deferredPatchesDigest = nil
        let job = runtime!.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: job, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: job) }
        let changes = JobChanges(job)
        if !patchOnly { try page.encoded(.png).write(to: job.appendingPathComponent("page.png")) }
        progress(patchOnly ? "整理画面…" : "检查文字…")
        let allowOpening = earlyTranslation && onTextReady != nil && !patchOnly
        do {
            try send(["directory": job.path, "kind": patchOnly ? "patches" : "page", "pageDigest": page.digest,
                      "earlyTranslation": allowOpening, "detectionScope": detectionScope ?? "",
                      "hintsPending": !patchOnly, "makePatches": makePatches])
        }
        catch {
            stopProcess(); cleanup()
            try runner.checkCancellation()
            throw AppError.message("本地识字连接已断开，请重试。")
        }
        // The worker can stop while Vision is still unwinding its request. Keep
        // the normal acknowledgement/cleanup loop below before deleting the job.
        let cancelJob = runner.addCancellationHandler {
            try? Data().write(to: job.appendingPathComponent("cancel"), options: .atomic)
        }
        defer { runner.removeCancellationHandler(cancelJob) }
        // Poll while Vision runs: reliable detector balloons do not wait for the
        // framework's cold initialization. The final pass still uses its evidence.
        let vision = OCRVisionMailbox(directory: job, parent: runner)
        defer { vision.close() }
        if !patchOnly { vision.start(image: page.image, imageFile: job.appendingPathComponent("page.png"), recognize: visionHints) }
        let deadline = Date().addingTimeInterval(90)
        var cancelStart: Date?
        var lastProgress = ""
        var deliveredText = false
        var deliveredOpening = false
        var awaitingPatches: OCRPage?
        var closedFile = OCRPatchFile(job.appendingPathComponent("closed.json"))
        var openFile = OCRPatchFile(job.appendingPathComponent("open.json"))
        struct State: Decodable {
            let phase: String
            var completed: Int?; var total: Int?; var page: OCRPage?; var message: String?
            var retainsPatches: Bool?
        }
        while Date() < deadline {
            if runner.isCancelled, cancelStart == nil {
                cancelStart = Date(); try Data().write(to: job.appendingPathComponent("cancel"))
            }
            if let start = cancelStart, Date().timeIntervalSince(start) > 3 {
                stopProcess(); cleanup(); throw CancellationError()
            }
            guard process?.isRunning == true else {
                cleanup(); try runner.checkCancellation(); throw AppError.message("本地识字未能启动，请重新打开助手。")
            }
            let state = (try? Data(contentsOf: job.appendingPathComponent("state.json")))
                .flatMap { try? JSONDecoder().decode(State.self, from: $0) }
            if !runner.isCancelled, !deliveredText,
               let data = try? Data(contentsOf: job.appendingPathComponent("text.json")),
               let text = try? JSONDecoder().decode(OCRPage.self, from: data), text.pendingRegions == nil {
                deliveredText = true
                if makePatches, onTextReady != nil { awaitingPatches = text }
                onTextReady?(text)
            } else if allowOpening, !deliveredOpening, !deliveredText, !runner.isCancelled,
                      state?.phase == "recognizing" || state?.phase == "verifying",
                      let data = try? Data(contentsOf: job.appendingPathComponent("opening.json")),
                      let opening = try? JSONDecoder().decode(OCRPage.self, from: data),
                      opening.review == .complete, (opening.pendingRegions ?? 0) > 0 {
                deliveredOpening = true
                onTextReady?(opening)
            }
            if state?.phase == "repairing", !runner.isCancelled, var text = awaitingPatches {
                let closed = closedFile.updates(), open = openFile.updates()
                if (!closed.isEmpty || !open.isEmpty), text.attachPatches(closed: closed, open: open),
                   !runner.isCancelled {
                    awaitingPatches = text
                    onTextReady?(text)
                }
            }
            if let state {
                switch state.phase {
                case "cancelled": throw CancellationError()
                case "error":
                    try runner.checkCancellation()
                    throw AppError.message(state.message ?? "本地识字失败。")
                case "done":
                    try runner.checkCancellation()
                    guard let result = state.page, result.pendingRegions == nil else { throw AppError.message("识字结果不完整。") }
                    if !deliveredText { onTextReady?(result) }
                    try runner.checkCancellation()
                    if result.review == .complete {
                        recentLock.withLock { recent.store(result, for: page.digest) }
                        if result.textOnly == true, state.retainsPatches == true { deferredPatchesDigest = page.digest }
                    }
                    return result
                default: break
                }
            }
            let message = state?.phase == "detecting" ? "查找气泡…" : state?.phase == "recognizing"
                ? "识字 \(state?.completed ?? 0)/\(state?.total ?? 0)"
                : state?.phase == "repairing" ? "整理画面…"
                : state?.phase == "verifying" ? "补充识字…"
                : FileManager.default.fileExists(atPath: runtime!.appendingPathComponent("state.json").path)
                    ? "检查文字…" : "加载识字模型…"
            if message != lastProgress { progress(message); lastProgress = message }
            changes.wait()
        }
        stopProcess(); cleanup()
        throw AppError.message("本地识字超时，请重试。")
    }

    static func visionHelperURL(resources: URL) -> URL {
        resources.deletingLastPathComponent().appendingPathComponent("Helpers/ShioriVision")
    }

    private static var bundledVisionHelper: URL {
        Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/ShioriVision")
    }

    // Kept available to standalone tests. Packaged builds prepare the same stable
    // helper executable used by actual pages; no screenshots are needed here.
    static func visionPreparationImage() -> CGImage? { VisionRecognition.visionPreparationImage() }

    static func prepareVision(runner: CommandRunner, helperURL: URL? = nil) {
        let helper = helperURL ?? bundledVisionHelper
        if FileManager.default.fileExists(atPath: helper.path) {
            guard FileManager.default.isExecutableFile(atPath: helper.path), !runner.isCancelled else { return }
            _ = try? runner.run(executable: helper, arguments: ["--prepare"],
                                directory: helper.deletingLastPathComponent(), timeout: 45)
            return
        }
        VisionRecognition.prepare(isCancelled: { runner.isCancelled }, perform: { request, work in
            performVision(request, runner: runner, perform: work)
        })
    }

    // Each request gets its own registration, including refinement requests.
    // The callback cannot cancel a later page after this request is finished.
    static func performVision(_ request: VNRequest, runner: CommandRunner?, perform: () throws -> Void) -> Bool {
        let registration = runner?.addCancellationHandler { request.cancel() }
        defer { if let registration { runner?.removeCancellationHandler(registration) } }
        guard runner?.isCancelled != true else { return false }
        do { try perform() } catch { return false }
        return runner?.isCancelled != true
    }

    static func textHints(in image: CGImage, runner: CommandRunner? = nil,
                          helperURL: URL? = nil, imageFile: URL? = nil,
                          helperTimeout: TimeInterval = 25) -> [[String: Any]]? {
        let helper = helperURL ?? bundledVisionHelper
        guard runner?.isCancelled != true else { return nil }
        // A missing helper is expected in standalone source tests. A present but
        // failed helper never falls back into another expensive in-process run.
        guard FileManager.default.fileExists(atPath: helper.path) else {
            return VisionRecognition.textHints(in: image, isCancelled: { runner?.isCancelled == true },
                perform: { request, work in performVision(request, runner: runner, perform: work) })
        }
        guard FileManager.default.isExecutableFile(atPath: helper.path) else { return nil }
        // Recognition already owns a PNG in its unique job directory. Borrow it
        // for this request; only the job's owner may remove this file.
        if let imageFile {
            return helperTextHints(imageFile: imageFile, helper: helper, runner: runner, timeout: helperTimeout)
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("shiori-vision-" + UUID().uuidString)
        do {
            try runner?.checkCancellation()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            defer { try? FileManager.default.removeItem(at: directory) }
            let file = directory.appendingPathComponent("page.png")
            guard let destination = CGImageDestinationCreateWithURL(file as CFURL, "public.png" as CFString, 1, nil) else { return nil }
            CGImageDestinationAddImage(destination, image, nil)
            guard CGImageDestinationFinalize(destination) else { return nil }
            return helperTextHints(imageFile: file, helper: helper, runner: runner, timeout: helperTimeout)
        } catch {
            return nil
        }
    }

    private static func helperTextHints(imageFile: URL, helper: URL, runner: CommandRunner?,
                                        timeout: TimeInterval) -> [[String: Any]]? {
        // A helper timeout must not cancel the page's mailbox: it still needs
        // to deliver [] so detector/NAR results can finish normally.
        let childRunner = CommandRunner()
        let cancellation = runner?.addCancellationHandler { childRunner.cancel() }
        defer { if let cancellation { runner?.removeCancellationHandler(cancellation) } }
        do {
            try childRunner.checkCancellation()
            let result = try childRunner.run(executable: helper, arguments: ["--image", imageFile.path],
                                             directory: helper.deletingLastPathComponent(), timeout: timeout)
            try childRunner.checkCancellation()
            guard result.status == 0,
                  let hints = try JSONSerialization.jsonObject(with: result.stdout) as? [[String: Any]] else { return nil }
            return hints
        } catch {
            return nil
        }
    }

}
