// Compiled by run_controller_regression.zsh with the production controller,
// editor, recognition cache and capture object under one Swift file scope.
import Foundation
import AppKit

private func require(_ value: Bool, _ message: String, line: Int = #line) throws {
    if !value { throw AppError.message("ControllerRegression line \(line): " + message) }
}

struct FixturePage {
    let full: CapturedPage
    let probe: CapturedPage
    let words: OCRPage

    init(_ shade: CGFloat, _ lines: [String]) throws {
        func image(_ side: Int) throws -> CapturedPage {
            let surface = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            surface.setFillColor(gray: shade, alpha: 1)
            surface.fill(CGRect(x: 0, y: 0, width: side, height: side))
            return try CapturedPage(image: surface.makeImage()!, displaySize: CGSize(width: 512, height: 512))
        }
        full = try image(512)
        probe = try image(128)
        let blocks = lines.enumerated().map { index, source in
            OCRBlock(id: String(index + 1), text: source,
                     bounds: DialogueBounds(x: 80 + 450 * Double(index), y: 80, width: 320, height: 320),
                     replacementAllowed: false)
        }
        words = OCRPage(blocks: blocks, skippedCount: 0, elapsed: 0)
    }
}

private extension ReaderCapture {
    func installReader() {
        source = CaptureSource(processID: ProcessInfo.processInfo.processIdentifier, title: "Fixture", identity: "fixture.reader")
        selectedID = 701
        openDocument("first")
        beginReading()
    }

    func openDocument(_ document: String) {
        fixtureTitle = nil
        windowTitle = "同名作品"
        contextKey = (source?.identity ?? "") + "|" + document
    }
}

private extension LocalOCR {
    func seed(_ page: FixturePage, textOnly: Bool = false) {
        var words = page.words
        words.textOnly = textOnly
        recentLock.withLock { recent.store(words, for: page.full.digest) }
    }
}

private extension BubbleEditor {
    func typeSource(_ text: String) { source.string = text; source.didChangeText() }
    func typeTranslation(_ text: String) { translation.string = text; translation.didChangeText() }
    var visibleTranslation: String { translation.string }
    func clickDone() { save() }
    func clickRecognize() { recognize() }
    func clickTranslate() { retranslate() }
}

private extension MangaOverlay {
    func edit(_ id: String? = nil) throws -> BubbleEditor {
        try require(editor == nil && !panel.isVisible, "unexpected active editor or visible overlay")
        selecting = true
        onEditingChanged?(true)
        if let id { editBubble(id) }
        else {
            let box = BubbleCorrection.selection(from: CGPoint(x: 30, y: 290), to: CGPoint(x: 260, y: 410), in: canvas.bounds.size)!
            canvas.onRegion?(box)
        }
        guard let editor, editor.window?.isVisible == false else { throw AppError.message("Cannot create hidden editor") }
        return editor
    }
    var canvasWords: [String] { canvas.bubbles.map { $0.dialogue.translation } }
    var currentDigest: String? { wantsVisible ? pageDigest : nil }
}

// Intercept every request, including unexpected URLs. A deliberately held
// response exercises cancellation when the reader returns before B is ready.
private final class ReaderProtocol: URLProtocol, @unchecked Sendable {
    static let lock = NSLock()
    static var title = "教授", hold = false, holdName = false, partial = false, calls = 0, delayed = 0
    static var count: Int { lock.withLock { calls } }
    static var held: Int { lock.withLock { delayed } }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let source = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "q" }?.value
        let text = Self.lock.withLock { () -> String? in
            Self.calls += 1
            if (source == "夜だ" && Self.hold) || (source == "ミミ" && Self.holdName) {
                Self.delayed += 1; return nil
            }
            if Self.partial { return source == "ミミ" ? "小咪" : "" }
            return ["ミミ": "美美", "先生": Self.title, "夜だ": "晚上了", "追加文": "新增文字",
                    "先生は来る": "老师会来"][source ?? ""] ?? ""
        }
        guard let text else { return }
        guard !text.isEmpty else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse)); return
        }
        let reply = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: reply, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: try! JSONSerialization.data(withJSONObject: ["sentences": [["trans": text]]]))
        client?.urlProtocolDidFinishLoading(self)
    }
}

private extension AppController {
    func until(_ reason: String, _ ready: () -> Bool) async throws {
        let end = Date().addingTimeInterval(5)
        while !ready() {
            try require(Date() < end, "Timeout \(reason) (\(statusText))")
            try await Task.sleep(nanoseconds: 1_000_000)
        }
    }

    func settle() async throws {
        try await until("waiting for page or editor") { !captureBusy && runner == nil && correctionRunner == nil }
        try require(pageFailure == nil, "page failure \(statusText)")
    }

    func automatic(_ page: FixturePage) async throws {
        capture.fixture = page
        await poll()
        if probeTracker.isSettling { await poll() }
        try await settle()
        let submissions = ReaderProtocol.count, reads = fullCaptures
        await poll()
        try require(submissions == ReaderProtocol.count && reads == fullCaptures && runner == nil && !tracker.needsSubmission,
                    "a stable frame was submitted twice")
    }

    func expect(_ page: FixturePage, _ words: [String], _ step: String) throws {
        let digest = page.full.digest
        try require(latestPage?.digest == digest && tracker.current?.digest == digest && shownEntry?.pageDigest == digest
                    && overlay.currentDigest == digest && correctionCandidates?.digest == digest,
                    "\(step) page or edit targets refer to another frame. Status \(statusText), model \(options.model)")
        try require(probeTracker.current?.digest == page.probe.digest && lastProbeDigest == page.probe.digest
                    && lastReaderProbe?.digest == page.probe.digest, "\(step) stale probe")
        try require(shownEntry?.translation.dialogues.map(\.translation) == words && overlay.canvasWords == words,
                    "\(step) expected \(words), actual \(overlay.canvasWords)")
        try require(shownEntry?.isReusable == true && shownEntry?.options == options, "\(step) wrong service or incomplete page")
    }

    func checkCopyMenu(enabled: Bool) throws {
        // Build the context menu without displaying it or writing to the clipboard.
        let menu = NSMenu()
        rebuildSourceActions(menu)
        guard let item = menu.item(withTitle: "复制本页译文") else { throw AppError.message("Missing page copy command") }
        try require(item.target === self && item.action == #selector(copyTranslation)
                    && validateMenuItem(item) == enabled, "the context menu bypassed the existing copy action or validation")
    }

    func saveFirst(_ name: String, on page: FixturePage) async throws {
        let editor = try overlay.edit("1")
        editor.typeTranslation(name)
        editor.clickDone()
        try require(!isCorrectingBubble, "save did not close the editor")
        try require(lastProbeDigest == nil && !overlay.isRetained, "save did not ask for fresh capture evidence")
        try await automatic(page)
    }

    func changedSource(_ page: FixturePage, root: URL) async throws {
        let sample = root.appendingPathComponent("bubble.txt")
        let editor = try overlay.edit("2")
        editor.typeSource("先生は来る")
        editor.clickDone()
        try require(isCorrectingBubble && editor.draft.translation.isEmpty,
                    "editing only the source allowed the old translation to be saved")
        try "先生は来る".write(to: sample, atomically: true, encoding: .utf8)
        let prior = ReaderProtocol.count
        editor.clickRecognize()
        try await settle()
        try require(ReaderProtocol.count == prior + 1 && editor.draft.translation == "老师会来",
                    "OCR agreeing with the edited source incorrectly reused the previous translation")

        editor.typeSource("先生は来ない")
        editor.clickTranslate()
        try await settle()
        try require(editor.visibleTranslation.isEmpty && editor.draft.translation.isEmpty,
                    "a failed translation left the positive translation beside the negated source")
        editor.clickDone()
        try require(isCorrectingBubble, "Done saved a mismatched source and translation after a failed request")
        editor.typeTranslation("老师不会来")
        try "先生は来ない".write(to: sample, atomically: true, encoding: .utf8)
        let calls = ReaderProtocol.count
        editor.clickRecognize()
        try await settle()
        try require(ReaderProtocol.count == calls && editor.draft.translation == "老师不会来",
                    "an explicitly edited translation was overwritten by repeated OCR")
        overlay.endCorrection()
        try await automatic(page)
        try require(try CorrectionStore(root: root).corrections(for: page.full, options: options).isEmpty,
                    "a rejected or cancelled source edit changed the disk archive")
    }

    func selectionCycle(_ a: FixturePage, name: String, title: String, root: URL) async throws {
        func disk() throws -> [Dialogue] { try CorrectionStore(root: root).corrections(for: a.full, options: options) }
        let sample = root.appendingPathComponent("bubble.txt")
        let draft = try overlay.edit("1")
        draft.typeTranslation("未保存的新译文")
        try "ミミ".write(to: sample, atomically: true, encoding: .utf8)
        draft.onAction?(.recognize)
        try await settle()
        try require(draft.draft.translation == "未保存的新译文", "recognition overwrote the active draft")
        try "未知".write(to: sample, atomically: true, encoding: .utf8)
        draft.onAction?(.recognize)
        try await settle()
        try require(draft.draft.source == "未知" && draft.draft.translation.isEmpty, "failed translation paired with stale text")
        overlay.endCorrection()
        try await automatic(a)
        try require(try disk().map(\.translation) == [name], "a cancelled edit changed the archive")

        try "追加文".write(to: sample, atomically: true, encoding: .utf8)
        let selection = try overlay.edit()
        try await settle()
        try require(selection.draft.translation == "新增文字", "selection did not reach the editor")
        try require(try disk().map(\.translation) == [name], "selection preview was saved")
        selection.clickDone()
        try await automatic(a)
        try expect(a, [name, title, "新增文字"], "save selection")
        guard let saved = try disk().first(where: \.isSelection) else { throw AppError.message("No saved selection") }
        try require(saved.bounds != nil && saved.replacementPNG == nil, "selection lost region or stored an image")

        let redrawn = try overlay.edit()
        try await settle()
        try require(overlay.selectionDraft?.location != saved.location, "test did not create an independent drag")
        redrawn.typeTranslation("修订文字")
        redrawn.clickDone()
        try await automatic(a)
        try expect(a, [name, title, "修订文字"], "redraw selection")
        let persisted = try disk().filter(\.isSelection)
        try require(persisted.map(\.location) == [saved.location] && persisted.first?.translation == "修订文字"
                    && shownEntry?.recognition?.blocks.map(\.id) == ["1", "2", saved.location],
                    "redrawing the same region duplicated the disk record or the recognized block")
        undoCorrection()
        try await settle()
        try expect(a, [name, title, "新增文字"], "undo redraw")
        try require(try disk().filter(\.isSelection).map(\.translation) == ["新增文字"],
                    "undo failed to restore precisely one saved region")

        let revised = title == "教授" ? "导师" : "教授"
        ReaderProtocol.lock.withLock { ReaderProtocol.title = revised }
        let previous = ReaderProtocol.count
        retranslate()
        try await settle()
        try require(ReaderProtocol.count == previous + 1, "retranslation also submitted a manual region")
        try expect(a, [name, revised, "新增文字"], "same-page retranslation")
        undoCorrection()
        try await settle()
        try expect(a, [name, revised, "新增文字"], "undo across revisions")
        let reopened = try overlay.edit(saved.location)
        reopened.onAction?(.restoreOriginal)
        try await automatic(a)
        try expect(a, [name, revised], "remove selection")
        try require(try disk().map(\.translation) == [name], "selection survived removal")
        undoCorrection()
        try await settle()
        try expect(a, [name, revised, "新增文字"], "undo selection removal")
        try require(try disk().last?.location == saved.location, "undo changed the stored rectangle ID")
        redoCorrection()
        try await settle()
        try expect(a, [name, revised], "redo selection removal")
        try require(try disk().map(\.translation) == [name], "redo left a stored selection")
    }

    func sameImageAcrossWorks(_ page: FixturePage, original: WorkProfile, name: String, title: String) async throws {
        func resume(_ document: String) async throws {
            readingEnabled = false
            toggleAuto()
            capture.openDocument(document)
            let before = fullCaptures
            readingEnabled = true
            toggleAuto()
            try await until("fresh capture of \(document)") { fullCaptures > before && !captureBusy }
            try await settle()
        }

        try require(activeWorkID == original.id && activeTerms == original.terms && !activeTerms.isEmpty,
                    "first work was missing its fixture glossary")
        try await resume("second")
        try expect(page, ["美美", title], "identical pixels in a second work")
        try require(activeWorkID != original.id && !activeWorkID.isEmpty && activeTerms.isEmpty && activeGuidance.isEmpty,
                    "switching documents with identical pixels reused the first work's settings")
        try require(corrections?.corrections(for: page.full, options: options).isEmpty == true
                    && !correctionHistory.canUndo && !correctionHistory.canRedo,
                    "corrections or undo history leaked into a different document")

        // A complete cached page must not silently replace a newer text-only
        // partial revision when Edit asks for its overlay.
        let key = PageKey(digest: page.full.digest, options: options)
        let complete = recentPages.lookup(key)
        overlayButton.state = .off
        toggleOverlay()
        try require(statusLabel.toolTip?.contains("⌃⇧") != true, "a hidden overlay advertised a pointer action")
        ocr?.seed(page, textOnly: true)
        ReaderProtocol.lock.withLock { ReaderProtocol.partial = true }
        retranslate()
        try await settle()
        ReaderProtocol.lock.withLock { ReaderProtocol.partial = false }
        try require(complete?.isReusable == true && recentPages.lookup(key)?.id == complete?.id
                    && shownEntry?.state == .interrupted && shownEntry?.textOnly == true
                    && shownEntry?.translation.dialogues.map(\.translation) == ["小咪"],
                    "fixture requires an older complete page alongside the current interrupted revision")
        ocr?.seed(page)
        let calls = ReaderProtocol.count
        captureBusy = true
        editBubble()
        try require(pendingEdit?.entry == shownEntry?.id && runner == nil, "edit was lost during a screenshot")
        captureBusy = false
        try await settle()
        try require(ReaderProtocol.count == calls + 1 && shownEntry?.isReusable == true
                    && shownEntry?.translation.dialogues.map(\.translation) == ["小咪", title],
                    "Edit restored the older cache or submitted a confirmed line again")

        try await resume("first")
        try expect(page, [name, title], "return to first work")
        try require(activeWorkID == original.id && activeTerms == original.terms && activeGuidance == original.style,
                    "returning to the first work lost its glossary or guidance")
    }

    func pollSameImageAcrossWorks(_ page: FixturePage, original: WorkProfile, name: String, title: String) async throws {
        // A native reader can replace the window title while keeping both
        // the window and its content unchanged. Do not restart reading here.
        let session = capture.detectionScope, scope = capture.readingScope
        let initialCalls = ReaderProtocol.count
        try require(scope?.windowID == 701 && scope?.document == nil && readingEnabled
                    && !tracker.needsSubmission && lastProbeDigest == page.probe.digest,
                    "the poll test needs an already submitted frame in a live native session")
        capture.fixtureTitle = "第三本"
        try await automatic(page)
        try expect(page, ["美美", title], "same image after a title change during automatic reading")
        try require(activeWorkID != original.id && activeTerms.isEmpty && ReaderProtocol.count == initialCalls + 2,
                    "an identical digest suppressed the new work's translation or leaked the previous correction")
        let third = activeWorkID
        let calls = ReaderProtocol.count, reads = fullCaptures
        for _ in 0..<3 { await poll() }
        try require(ReaderProtocol.count == calls && fullCaptures == reads && !tracker.needsSubmission,
                    "the new work was repeatedly captured or translated on an unchanged frame")

        // Switch again while one request is held. The previous work must
        // release its runner even though the new request has the same digest.
        let held = ReaderProtocol.held
        ReaderProtocol.lock.withLock { ReaderProtocol.holdName = true }
        capture.fixtureTitle = "第四本"
        await poll()
        try await until("pending same-frame translation") { ReaderProtocol.held > held }
        try require(runner != nil && activeWorkID != third, "a new work did not start its own translation")
        ReaderProtocol.lock.withLock { ReaderProtocol.holdName = false }
        capture.openDocument("first")
        try await automatic(page)
        try expect(page, [name, title], "original work after cancelling a same-frame request")
        try require(activeWorkID == original.id && activeTerms == original.terms && capture.readingScope == scope
                    && capture.detectionScope == session && readingEnabled && !tracker.needsSubmission,
                    "the poll path lost corrections, crossed work boundaries or restarted the reading session")
    }

    func servicePause(root: URL) async throws {
        let page = try FixturePage(0.55, ["今日は", "帰るよ"])
        let quota = root.appendingPathComponent("quota"), hold = root.appendingPathComponent("hold")
        ocr?.seed(page)
        providerBox.selectItem(at: 1)
        func beginRetry() async throws -> String {
            try Data().write(to: quota)
            readingEnabled = true
            providerChanged()
            try await automatic(page)
            let key = PageKey(digest: page.full.digest, options: options)
            try require(!readingEnabled && capture.isReading && nextPage == nil && statusText.contains("额度")
                        && shownEntry?.state == .interrupted && shownEntry?.translation.untranslatedCount == 1
                        && overlay.currentDigest == page.full.digest && overlay.canvasWords.first == "今天"
                        && recentPages.lookup(key) == nil, "service denial lost the confirmed line or cached an incomplete page")
            let confirmedID = shownEntry!.id
            try FileManager.default.removeItem(at: quota)
            try Data().write(to: hold)
            translateCurrent()
            try await until("provisional repair") {
                shownEntry?.state == .translating && shownEntry?.translation.translatedCount == 2
            }
            try FileManager.default.removeItem(at: hold)
            return confirmedID
        }

        _ = try await beginRetry()
        capture.fixture = try FixturePage(0.95, ["夜だ"])
        await poll()
        if probeTracker.isSettling { await poll() }
        try require(runner == nil && latestPage?.digest == capture.fixture?.full.digest && shownEntry == nil
                    && !overlay.isRetained, "page turn resurrected a cancelled repair")

        _ = try await beginRetry()
        let work = activeWorkID
        capture.openDocument("other")
        await poll()
        try require(runner == nil && activeWorkID != work && shownEntry == nil && !overlay.isRetained,
                    "same pixels in a different work resurrected a cancelled repair")

        _ = try await beginRetry()
        modelBox.addItem(withTitle: "other-model")
        modelBox.selectItem(withTitle: "other-model")
        optionsChanged()
        try require(runner == nil && shownEntry == nil && !overlay.isRetained, "model switch resurrected a cancelled repair")
        modelBox.selectItem(withTitle: "fixture-model")
        optionsChanged()

        let confirmedID = try await beginRetry()
        capture.fixtureInBackground = true
        await poll()
        capture.fixtureInBackground = false
        await poll()
        try require(runner == nil && !readingEnabled && shownEntry?.id == confirmedID && statusText.contains("额度")
                    && PageAction.manual(for: shownEntry) == .retryMissing, "background cancellation lost the confirmed revision")
        try require(overlay.currentDigest == page.full.digest && overlay.canvasWords == ["今天", ""],
                    "returning to the page should leave the second bubble available for correction without provisional text")
        translateCurrent()
        try await settle()
        try expect(page, ["今天", "回家吧"], "manual repair after quota recovery")
        try require(!readingEnabled && shownEntry?.timings?.codexRequests == 1 && shownEntry?.translation.pauseReason == nil,
                    "manual repair should submit only the missing line and leave automatic translation off")
    }

    func exercise(root: URL) async throws {
        defaults.set(false, forKey: "diagnostics")
        defaults.set("google", forKey: "translationProvider")
        defaults.set("fixture-model", forKey: "selectedModel")
        defaults.set(true, forKey: "showOverlay")
        defaults.set(false, forKey: "earlyTranslation")
        defaults.set(false, forKey: CodexSpeed.key)
        defaults.set("low", forKey: "effort")
        applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
        applyModels([ModelInfo(slug: "fixture-model", display_name: "Offline", visibility: "list",
                               input_modalities: ["text"], supported_reasoning_levels: nil)])
        corrections = try CorrectionStore(root: root)
        ocr = try LocalOCR(support: root, resources: root, engineRoot: root, visionHints: { _, _ in [] })
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [ReaderProtocol.self]
        google = GoogleTranslationClient(configuration: cfg)
        try "Offline".write(to: root.appendingPathComponent("translator.txt"), atomically: true, encoding: .utf8)
        client = try CodexClient(resources: root, workspace: root,
            executableURL: URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL)
        defer { stopWork(); google?.shutdown(); client?.shutdown(); ocr?.shutdown() }
        let a = try FixturePage(0.2, ["ミミ", "先生"]), b = try FixturePage(0.9, ["夜だ"])
        ocr?.seed(a); ocr?.seed(b)
        capture.installReader()
        let profiles = try WorkProfileStore(directory: root)
        var first = try profiles.resolve(context: capture.contextKey, title: capture.windowTitle)
        first.terms = [WorkTerm(source: "葵", translation: "小葵")]
        first.style = "保留敬称"
        try profiles.save(first)
        workProfiles = profiles
        try checkCopyMenu(enabled: false)
        readingEnabled = true
        try await automatic(a)
        var name = "美美", title = "教授"
        try expect(a, [name, title], "initial page")
        try checkCopyMenu(enabled: true)
        let current = shownEntry
        try require(current?.translation.copyText == [name, title].joined(separator: "\n\n"),
                    "copy must exclude internal detection IDs")
        shownEntry = PageResult(options: options, pageDigest: a.full.digest,
                                translation: PageTranslation(summary: "", dialogues: [], notes: ""), elapsed: 0)
        try checkCopyMenu(enabled: false)
        captureBusy = true
        editBubble()
        shownEntry = current
        captureBusy = false
        try require(pendingEdit == nil && !isCorrectingBubble, "edit crossed a page revision")
        let help = statusLabel.toolTip ?? ""
        try require(overlay.renderedCount == 0 && help.contains("⌃⇧") && help.contains("右键") && help.contains("复制本页译文"),
                    "the status tooltip did not explain how to read translations that could not be overlaid")
        try await changedSource(a, root: root)
        try expect(a, [name, title], "cancelled source edit")
        for i in 1...100 {
            let edit = "米米\(i)"
            try await saveFirst(edit, on: a)
            try expect(a, [edit, title], "edit \(i)")
            undoCorrection()
            try await settle()
            try expect(a, [name, title], "undo \(i)")
            redoCorrection()
            try await settle()
            try expect(a, [edit, title], "redo \(i)")
            name = edit

            let early = i.isMultiple(of: 2), held = ReaderProtocol.held
            ReaderProtocol.lock.withLock { ReaderProtocol.hold = early }
            capture.fixture = b
            retranslate()
            try await until("manual B") { !captureBusy && (!early || ReaderProtocol.held > held) }
            try require(latestPage?.digest == b.full.digest && lastProbeDigest == b.probe.digest
                        && lastReaderProbe?.digest == b.probe.digest, "manual B retained automatic A probe")
            if early {
                try require(runner != nil && shownEntry == nil && !overlay.isRetained, "old A visible before B result")
            } else {
                try await settle()
                try expect(b, ["晚上了"], "completed B")
            }
            try await automatic(a)
            try expect(a, [name, title], "return A \(i)")
            try require(corrections?.corrections(for: b.full, options: options).isEmpty == true, "page B inherited A edits")

            if i.isMultiple(of: 5) {
                providerBox.selectItem(at: 1); providerChanged()
                try await automatic(a)
                try expect(a, [name, "老师"], "Codex switch")
                if i == 5 {
                    let menu = NSMenu()
                    rebuildSourceActions(menu)
                    let toggle = menu.item(withTitle: "逐个显示气泡")
                    try require(toggle?.state == .on && toggle?.action == #selector(toggleBubbleReveal),
                                "the burst display setting should be enabled initially")
                    let current = options
                    toggleBubbleReveal()
                    rebuildSourceActions(menu)
                    try require(menu.item(withTitle: "逐个显示气泡")?.state == .off && options == current
                                && !earlyTranslation && runner == nil, "a visual preference changed the translation job")
                    toggleBubbleReveal()
                }
                name += "改"
                try await saveFirst(name, on: a)
                providerBox.selectItem(at: 0); providerChanged()
                try await automatic(a)
                undoCorrection()
                try await settle()
                try expect(a, [name, title], "Google after cross-service undo")
                try await selectionCycle(a, name: name, title: title, root: root)
                title = ReaderProtocol.lock.withLock { ReaderProtocol.title }
            }
        }
        try await sameImageAcrossWorks(a, original: first, name: name, title: title)
        try require(ReaderProtocol.held == 50 && !overlay.isVisible && !popover.isShown, "unexpected cancellation or visible UI")
        try await pollSameImageAcrossWorks(a, original: first, name: name, title: title)
        try await servicePause(root: root)
        print("PASS: cancelling a live repair preserves only confirmed lines on return, clears on page, work or model changes")
        print("PASS: a denied repair pauses automatic reading, retains the confirmed line and allows a targeted retry")
        print("PASS: 100 A → manual B → A cycles, 50 interrupted, 50 completed, 100 edit/undo/redo sequences")
        print("PASS: 20 service round trips, draft checks, selection redraws, undo, removals and same-page retranslations")
        print("PASS: source-only changes, OCR confirmation, failed retranslation and a manually paired draft")
        print("PASS: page copy action, availability and peek guidance for translations omitted from the overlay")
        print("PASS: identical page across same-title works, old complete cache beside an interrupted text-only edit")
        print("PASS: live automatic polls across native works with identical pixels, including an in-flight cancellation")
    }
}

@main
struct ControllerRegression {
    static let suite = "shiori.controller.tests." + UUID().uuidString
    @MainActor static func main() async {
        do {
            if CommandLine.arguments.contains("app-server") { try localCodex(); return }
            NSApplication.shared.setActivationPolicy(.prohibited)
            defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
            try await AppController().exercise(root: URL(fileURLWithPath: CommandLine.arguments[1]))
        } catch {
            FileHandle.standardError.write(Data(("FAIL: " + error.localizedDescription + "\n").utf8))
            exit(1)
        }
    }

    // The subprocess speaks only the small JSON-RPC subset needed by the fixture.
    static func localCodex() throws {
        func emit(_ object: [String: Any]) throws {
            var data = try JSONSerialization.data(withJSONObject: object); data.append(10)
            try FileHandle.standardOutput.write(contentsOf: data)
        }
        while let line = readLine() {
            guard let call = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  let id = call["id"] as? Int else { continue }
            var result: [String: Any] = [:]
            switch call["method"] as? String {
            case "account/read": result = ["account": ["type": "chatgpt"]]
            case "thread/start": result = ["thread": ["id": "test-\(id)"]]
            case "turn/start":
                let params = call["params"] as! [String: Any]
                let thread = params["threadId"] as! String
                try emit(["id": id, "result": ["turn": ["id": "test"]]])
                let prompt = (params["input"] as! [[String: Any]])[0]["text"] as! String
                var text = #"{"1":"老师","message":"","status":"ok"}"#
                if prompt.contains("帰るよ") {
                    if !prompt.contains("请补译") {
                        text = #"{"1":"今天","2":"","message":"","status":"partial"}"#
                    } else if FileManager.default.fileExists(atPath: "quota") {
                        try emit(["method": "turn/completed", "params": ["threadId": thread,
                                  "turn": ["status": "failed", "error": ["message": "usage limit"]]]])
                        continue
                    } else {
                        let request = prompt.components(separatedBy: "\n").last ?? ""
                        try require(request.contains("帰るよ") && !request.contains("今日は"), "retry requested a confirmed line")
                        text = #"{"1":"回家吧","message":"","status":"ok"}"#
                    }
                }
                let held = FileManager.default.fileExists(atPath: "hold")
                try emit(["method": "item/completed", "params": ["threadId": thread, "item": ["type": "agentMessage", "text": text]]])
                if held { continue }
                try emit(["method": "turn/completed", "params": ["threadId": thread, "turn": ["status": "completed"]]])
                continue
            default: break
            }
            try emit(["id": id, "result": result])
        }
    }
}
