import Foundation

// A reviewed opening group can overlap recognition of the remaining text.
// The whole-page snapshot is authoritative, followed only by patch completion.
enum TranslationPipeline {
    typealias Translate = (OCRPage, OCRPage, @escaping (PageTranslation) -> Void) throws -> PageTranslation

    static func run(runner: CommandRunner, began: Date = Date(), captureTime: Double = 0, corrections: [Dialogue] = [],
                    renderPatches: Bool = true,
                    recognize: (@escaping (OCRPage) -> Void) throws -> OCRPage,
                    translate: @escaping Translate,
                    preview: @escaping (PageTranslation, PageTimings, OCRReview) -> Void)
        throws -> (translation: PageTranslation, timings: PageTimings, recognition: OCRPage) {
        let state = PageTranslationJob(began: began, captureTime: captureTime, runner: runner, corrections: corrections,
                                       renderPatches: renderPatches, preview: preview)
        let finished = DispatchGroup()
        func accept(_ page: OCRPage, final: Bool) {
            guard let work = state.accept(page, final: final) else { return }
            finished.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                defer { finished.leave() }
                let result = Result {
                    try runner.checkCancellation()
                    return try translate(work.request, work.page) { state.update($0, batch: work.batch) }
                }
                if state.finish(result, batch: work.batch) { runner.cancel() }
            }
        }
        do {
            let final = try recognize { accept($0, final: false) }
            try runner.checkCancellation()
            accept(final, final: true)
            if let failure = state.failure { throw failure }
            while finished.wait(timeout: .now() + 0.05) != .success {
                try runner.checkCancellation()
            }
            try runner.checkCancellation()
            return try state.result()
        } catch {
            runner.cancel()
            _ = finished.wait(timeout: .now() + 5)
            throw state.failure ?? error
        }
    }

    // Use current geometry for detected bubbles. A hand-drawn rectangle is
    // independent of detection and belongs only to this exact page and work.
    static func applyingCorrections(_ ocr: OCRPage, corrections: [Dialogue]) -> OCRPage {
        var adjusted = ocr
        if let skipped = adjusted.skippedBlocks, !skipped.isEmpty {
            var ids = Set(ocr.blocks.map(\.id))
            let unique = skipped.filter { ids.insert($0.id).inserted }
            adjusted.skippedBlocks = unique
            adjusted.skippedCount = max(unique.count, ocr.skippedCount - (skipped.count - unique.count))
        }
        guard !corrections.isEmpty else { return adjusted }
        if let skipped = adjusted.skippedBlocks, !skipped.isEmpty {
            let recovered = Set(skipped.compactMap { block -> String? in
                guard let edit = correction(for: block, in: corrections),
                      edit.userEdited == true,
                      !edit.original.isEmpty, !edit.translation.isEmpty else { return nil }
                return block.id
            })
            let ordered = adjusted.correctionBlocks
            adjusted.skippedBlocks = skipped.filter { !recovered.contains($0.id) }
            adjusted.skippedCount = max(0, adjusted.skippedCount - recovered.count)
            let remaining = Set(adjusted.skippedBlocks?.map(\.id) ?? [])
            adjusted.blocks = ordered.filter { !remaining.contains($0.id) }
        }
        adjusted.blocks = adjusted.blocks.map { block -> OCRBlock in
            guard let value = correction(for: block, in: corrections) else { return block }
            // A redraw reuses the selection ID, but its previous OCR snapshot still has the old rectangle.
            let bounds = value.isSelection ? (value.bounds ?? block.bounds) : block.bounds
            return OCRBlock(id: block.id, text: value.original, bounds: bounds,
                replacementPNG: block.replacementPNG, replacementAllowed: block.replacementAllowed,
                textStyle: block.textStyle, layoutBounds: block.layoutBounds, layoutRegions: block.layoutRegions,
                vertical: block.vertical, fontSize: block.fontSize, uncertainFragments: nil, readingOrder: block.readingOrder,
                verifiedOpenPNG: block.verifiedOpenPNG)
        }
        if adjusted.pendingRegions == nil {
            var ids = Set(adjusted.blocks.map(\.id))
            for value in corrections where value.isSelection && value.userEdited == true {
                guard !value.translation.isEmpty, let bounds = value.bounds,
                      bounds.rect(in: CGSize(width: 1000, height: 1000)) != nil,
                      ids.insert(value.location).inserted else { continue }
                adjusted.blocks.append(OCRBlock(id: value.location, text: value.original,
                                                bounds: bounds, replacementAllowed: false))
            }
        }
        return adjusted
    }

    static func correction(for block: OCRBlock, in corrections: [Dialogue]) -> Dialogue? {
        func overlap(_ value: Dialogue) -> Double {
            guard let a = block.bounds.rect(in: CGSize(width: 1000, height: 1000)),
                  let b = value.bounds?.rect(in: CGSize(width: 1000, height: 1000)) else { return 0 }
            let shared = a.intersection(b)
            if shared.isNull { return 0 }
            return shared.width*shared.height / (a.width*a.height + b.width*b.height-shared.width*shared.height)
        }
        if let exact = corrections.last(where: {
            $0.location == block.id && ($0.correctionEngine == nil || $0.correctionEngine == LocalOCR.engineVersion || overlap($0) > 0.5)
        }) { return exact }
        if block.id.hasPrefix("selection:") { return nil }
        let nearby = corrections.filter {
            !$0.isSelection && overlap($0) > 0.85 && ($0.original == block.text || ($0.correctionEngine != nil && $0.correctionEngine != LocalOCR.engineVersion))
        }
        if let textMatch = nearby.last(where: { $0.original == block.text }) { return textMatch }
        return nearby.count == 1 ? nearby[0] : nil
    }

    fileprivate static func bindCorrection(_ value: Dialogue, to block: OCRBlock) -> Dialogue {
        var rebound = Dialogue.recognized(block, text: value.translation)
        rebound.preserveOriginal = value.preserveOriginal
        rebound.uncertainRanges = value.uncertainRanges
        rebound.userEdited = value.userEdited
        rebound.userRestoredOriginal = value.userRestoredOriginal
        rebound.correctionEngine = value.correctionEngine
        return rebound
    }

    static func bind(_ translated: PageTranslation, to ocr: OCRPage, allowedIDs: Set<String>? = nil) -> PageTranslation {
        let mapped = Dictionary(translated.dialogues.map { ($0.location, $0) }, uniquingKeysWith: { first, _ in first })
        let dialogues = ocr.blocks.compactMap { block -> Dialogue? in
            guard let text = mapped[block.id], text.original == block.text else { return nil }
            if let allowedIDs, !allowedIDs.contains(block.id) { return nil }
            if text.userEdited == true || text.userRestoredOriginal == true { return bindCorrection(text, to: block) }
            return Dialogue.recognized(block, text: text.translation)
        }
        return PageTranslation(summary: translated.summary, dialogues: dialogues, notes: translated.notes,
                               skippedCount: ocr.skippedCount + ocr.blocks.count - dialogues.count,
                               ocrSkippedCount: ocr.skippedCount)
    }

    static func earlyPatchIsReady(_ block: OCRBlock) -> Bool {
        // Never invoke the renderer's legacy white-cover fallback on a draft.
        guard block.replacementAllowed == true, let data = block.replacementPNG else { return false }
        if block.textStyle != nil { return block.verifiedOpenPNG == data }
        return OCRBlock.validPatch(data)
    }
}

private final class PageTranslationJob: @unchecked Sendable {
    private let lock = NSLock()
    private let began: Date
    private let captureTime: Double
    private let runner: CommandRunner
    private let corrections: [Dialogue]
    private let renderPatches: Bool
    private let preview: (PageTranslation, PageTimings, OCRReview) -> Void

    private var geometry: OCRPage?
    private var final = false
    private var readyPatches: [String: Data]?
    private struct Batch {
        let ids: Set<String>
        var translation: PageTranslation?
        var completed = false
    }
    private var batches: [Batch] = []
    private var error: Error?
    private var splitFailure: Error?
    private var hasConfirmedBatch: Bool {
        batches.contains { $0.completed && ($0.translation?.translatedCount ?? 0) > 0 }
    }
    private var ocrTime = 0.0
    private var ocrCompletion: Double?
    private var translationBegan: Date?
    private var translationEnded: Date?
    private var firstResult: Double?
    private var lastVisible: [String] = []
    private var hasPublished = false

    init(began: Date, captureTime: Double, runner: CommandRunner, corrections: [Dialogue], renderPatches: Bool,
         preview: @escaping (PageTranslation, PageTimings, OCRReview) -> Void) {
        self.began = began; self.captureTime = captureTime; self.runner = runner; self.corrections = corrections
        self.renderPatches = renderPatches; self.preview = preview
    }

    func accept(_ input: OCRPage, final: Bool) -> (request: OCRPage, page: OCRPage, batch: Int)? {
        let page = TranslationPipeline.applyingCorrections(input, corrections: corrections)
        // Cumulative patch messages do not require re-decoding all closed
        // balloons. The open-artwork authorization is checked on every handoff.
        var ready: [String: Data]?
        if !final && renderPatches {
            let prior = lock.withLock { readyPatches }
            ready = [:]
            for block in page.blocks where block.replacementAllowed == true {
                guard let data = block.replacementPNG else { continue }
                if (block.textStyle == nil && prior?[block.id] == data) || TranslationPipeline.earlyPatchIsReady(block) {
                    ready?[block.id] = data
                }
            }
        }
        return lock.withLock {
            guard error == nil, !runner.isCancelled, !self.final else { return nil }
            let previous = geometry
            guard Set(page.blocks.map(\.id)).count == page.blocks.count else {
                error = AppError.message("识字结果包含重复气泡，请重新识别。")
                return nil
            }
            if let pending = page.pendingRegions {
                guard !final, previous == nil, pending > 0, !page.blocks.isEmpty, page.review == .complete else {
                    error = AppError.message("识字结果不完整。")
                    return nil
                }
            }
            if let previous {
                // An opening must be an unchanged, ordered subset of the final
                // page. Patch completion must match the whole text exactly.
                var comparable = page
                if previous.pendingRegions != nil {
                    let priorIDs = Set(previous.blocks.map(\.id))
                    comparable.blocks.removeAll { !priorIDs.contains($0.id) }
                }
                guard previous.hasSameText(as: comparable) else {
                    error = AppError.message("识字与叠层内容不一致，请重新识别。")
                    return nil
                }
            }
            geometry = page
            self.final = final
            readyPatches = ready
            let elapsed = Date().timeIntervalSince(began)
            let newText = previous == nil || previous?.pendingRegions != nil
            if newText && page.pendingRegions == nil { ocrTime = max(0, elapsed - captureTime) }
            if final { ocrCompletion = elapsed }
            publish(geometryChanged: newText || final)
            guard newText, !batches.contains(where: { $0.translation?.pauseReason != nil }) else { return nil }
            let sent = batches.first?.ids ?? []
            let requested = page.blocks.filter { !sent.contains($0.id) && TranslationPipeline.correction(for: $0, in: corrections) == nil }
            guard !requested.isEmpty else { return nil }
            if translationBegan == nil { translationBegan = Date() }
            translationEnded = nil
            batches.append(Batch(ids: Set(requested.map(\.id))))
            return (OCRPage(blocks: requested, skippedCount: 0, elapsed: page.elapsed, review: page.review), page, batches.count-1)
        }
    }

    private func timing() -> PageTimings {
        let translationTime = translationBegan.map { (translationEnded ?? Date()).timeIntervalSince($0) } ?? 0
        return PageTimings(ocr: ocrTime, codex: translationTime, firstResult: firstResult,
                           capture: captureTime, firstRequest: translationBegan?.timeIntervalSince(began),
                           ocrCompletion: ocrCompletion, translationBatches: batches.count,
                           codexRequests: runner.codexRequests,
                           firstSent: runner.firstRequestAt?.timeIntervalSince(began),
                           firstReply: runner.firstTranslationAt?.timeIntervalSince(began),
                           ocrStages: geometry?.stages, ocrRegions: geometry?.regions)
    }

    private func resultPage(_ page: OCRPage, visibleOnly: Bool) -> PageTranslation {
        var byID: [String: Dialogue] = [:]
        for batch in batches {
            for dialogue in batch.translation?.dialogues ?? [] where batch.ids.contains(dialogue.location) {
                byID[dialogue.location] = dialogue
            }
        }
        let dialogues = page.blocks.compactMap { block -> Dialogue? in
            let ready = !visibleOnly || readyPatches == nil || readyPatches?[block.id] != nil
            if let manual = TranslationPipeline.correction(for: block, in: corrections) {
                var rebound = TranslationPipeline.bindCorrection(manual, to: block)
                if !ready { rebound.replacementAllowed = false }
                return rebound
            }
            guard ready, let value = byID[block.id], value.original == block.text else { return nil }
            return Dialogue.recognized(block, text: value.translation)
        }
        var notes = batches.compactMap { $0.translation?.notes }.filter { !$0.isEmpty }
        var pauseReason = batches.compactMap { $0.translation?.pauseReason }.first
        if let splitFailure {
            notes.append(splitFailure.localizedDescription)
            if (splitFailure as? AppError)?.needsUserAction == true { pauseReason = splitFailure.localizedDescription }
        }
        return PageTranslation(summary: batches.first?.translation?.summary ?? "", dialogues: dialogues,
            notes: notes.joined(separator: "\n"), skippedCount: page.skippedCount + (page.pendingRegions ?? 0) + page.blocks.count - dialogues.count,
            ocrSkippedCount: page.skippedCount, pauseReason: pauseReason)
    }

    private func publish(geometryChanged: Bool = false) {
        guard !runner.isCancelled, let geometry else { return }
        let page = resultPage(geometry, visibleOnly: true)
        guard hasPublished || !page.dialogues.isEmpty else { return }
        // A new mask for a saved edit can make it drawable without changing
        // its text. Repairs for untranslated regions need no AppKit relayout.
        let words = page.dialogues.flatMap { [$0.location, $0.translation, $0.replacementAllowed == false ? "0" : "1"] }
        guard geometryChanged || words != lastVisible else { return }
        hasPublished = true; lastVisible = words
        if firstResult == nil, page.dialogues.contains(where: {
            $0.preserveOriginal != true && (!renderPatches || $0.replacementAllowed != false)
        }) {
            firstResult = Date().timeIntervalSince(began)
        }
        preview(page, timing(), geometry.review)
    }

    func update(_ translation: PageTranslation, batch: Int) {
        lock.withLock {
            guard error == nil, !runner.isCancelled, !batches[batch].completed else { return }
            batches[batch].translation = translation
            publish()
        }
    }

    func finish(_ result: Result<PageTranslation, Error>, batch: Int) -> Bool {
        lock.withLock {
            batches[batch].completed = true
            if batches.allSatisfy(\.completed) { translationEnded = Date() }
            switch result {
            case .success(let translation):
                guard error == nil, !runner.isCancelled else { return false }
                batches[batch].translation = translation
                publish()
                return false
            case .failure(let failure):
                if failure is CancellationError { return true }
                guard error == nil, !runner.isCancelled else { return false }
                // Retract this stream. A sibling may have finished already, or
                // still be waiting for OCR. Never launch more work after denial.
                batches[batch].translation = nil
                let split = batches.count > 1 || geometry?.pendingRegions != nil
                if split && (hasConfirmedBatch || (failure as? AppError)?.needsUserAction != true) {
                    splitFailure = failure
                    publish()
                    return false
                }
                error = failure
                return true
            }
        }
    }

    func result() throws -> (PageTranslation, PageTimings, OCRPage) {
        try lock.withLock {
            if let error { throw error }
            if let splitFailure, !hasConfirmedBatch { throw splitFailure }
            guard final, let geometry else { throw AppError.message("识字结果不完整。") }
            return (resultPage(geometry, visibleOnly: false), timing(), geometry)
        }
    }

    var failure: Error? { lock.withLock { error } }
}
