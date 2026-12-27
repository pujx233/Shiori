import AppKit

@main
struct SelectionTests {
    @MainActor static func main() throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        func check(_ condition: Bool, _ title: String) throws {
            guard condition else { throw AppError.message("FAIL: " + title) }
            print("PASS: " + title)
        }
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let context = CGContext(data: nil, width: 1200, height: 800, bitsPerComponent: 8, bytesPerRow: 4800,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(gray: 1, alpha: 1); context.fill(CGRect(x: 0, y: 0, width: 1200, height: 800))
        let image = context.makeImage()!
        let page = try CapturedPage(image: image, displaySize: CGSize(width: 600, height: 450),
            contentRect: CGRect(x: 0, y: 50, width: 600, height: 400))
        let canvas = TranslationCanvas(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        let window = NSPanel(contentRect: canvas.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = canvas
        func event(_ type: NSEvent.EventType, _ x: Double, _ y: Double) -> NSEvent {
            NSEvent.mouseEvent(with: type, location: CGPoint(x: x, y: 400-y), modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!
        }
        var regions = [Dialogue](), clicks = [String](), cancelled = false
        canvas.onRegion = { regions.append($0) }
        canvas.onSelect = { clicks.append($0) }
        canvas.onCancel = { cancelled = true }
        canvas.selecting = true
        canvas.mouseDown(with: event(.leftMouseDown, 450, 200))
        canvas.mouseDragged(with: event(.leftMouseDragged, 300, 100))
        try check(canvas.selectionRect == CGRect(x: 300, y: 100, width: 150, height: 100), "reverse drag on a blank page")
        canvas.mouseUp(with: event(.leftMouseUp, 300, 100))
        try check(regions.count == 1 && !cancelled && canvas.selectionRect == nil, "one rectangle on release")
        let first = regions[0]
        let crop = try BubbleCorrection.crop(first, from: page)
        try check(first.isSelection && first.replacementAllowed == false && first.replacementPNG == nil, "manual rectangle never authorizes erasure")
        try check(first.bounds?.x == 500 && first.bounds?.y == 250 && crop.image.width == 300 && crop.image.height == 200, "Retina crop excludes toolbar exactly once")
        let edit = try BubbleCorrection.edited(first, source: "先生は来ない", translation: "老师不来")
        let original = PageTranslation(summary: "", dialogues: [], notes: "", skippedCount: 2, ocrSkippedCount: 1)
        let updated = BubbleCorrection.replacing(edit, in: original, order: [])
        try check(updated.untranslatedCount == 1 && updated.ocrSkippedCount == 1, "new rectangle cannot consume unrelated missing work")
        canvas.setTranslation(updated, image: image)
        try check(canvas.items.count == 1 && canvas.items.first?.rect.minX == 300, "caption rendered inside the selection")
        canvas.mouseDown(with: event(.leftMouseDown, 310, 110))
        canvas.mouseUp(with: event(.leftMouseUp, 311, 110))
        try check(clicks == [first.location], "a click still opens the saved rectangle")
        canvas.mouseDown(with: event(.leftMouseDown, 315, 125))
        canvas.mouseUp(with: event(.leftMouseUp, 615, 455))
        try check(clicks.count == 1 && regions.count == 2 && regions.last?.bounds?.width == 475, "drag across a bubble clips at the viewport")
        try check(regions[0].location != regions[1].location, "independent IDs for multiple selections")
        canvas.mouseDown(with: event(.leftMouseDown, 300, 75))
        canvas.selecting = false; canvas.selecting = true
        canvas.mouseUp(with: event(.leftMouseUp, 400, 185))
        try check(regions.count == 2, "cancelled drag cannot cross editing sessions")
        canvas.rightMouseDown(with: event(.rightMouseDown, 300, 75))
        try check(cancelled, "secondary click cancels selection")
        let options = TranslationOptions(model: "test", effort: "low", context: "work:sample")
        let store = try CorrectionStore(root: scratch)
        try store.save([edit], for: page, options: options)
        let saved = try CorrectionStore(root: scratch).corrections(for: page, options: options)
        try check(saved.first?.location == edit.location && saved.first?.bounds?.x == 500, "relaunch restores position and identity")
        let empty = OCRPage(blocks: [], skippedCount: 0, elapsed: 0)
        let restored = TranslationPipeline.applyingCorrections(empty, corrections: saved)
        try check(TranslationPipeline.applyingCorrections(restored, corrections: saved).blocks.count == 1, "replaying edits is idempotent")
        let replay = try TranslationPipeline.run(runner: CommandRunner(), corrections: saved, recognize: { ready in
            ready(empty); return empty
        }, translate: { _, _, _ in throw AppError.message("unexpected provider request") }, preview: { _, _, _ in })
        try check(replay.translation.dialogues.first?.translation == "老师不来" && replay.timings.translationBatches == 0,
                  "manual-only page has no translation request")
        let block = OCRBlock(id: "detected", text: edit.original, bounds: edit.bounds!)
        try check(TranslationPipeline.correction(for: block, in: saved) == nil, "a selection never claims an overlapping automatic ID")
        let again = BubbleCorrection.selection(from: CGPoint(x: 301, y: 101), to: CGPoint(x: 451, y: 201),
                                                in: canvas.bounds.size)!
        let revision = try BubbleCorrection.edited(again, source: "先生は来る", translation: "老师会来")
        let merged = BubbleCorrection.mergingSelection(revision, with: saved)
        try check(revision.location != edit.location && merged.location == edit.location
                  && merged.translation == revision.translation && merged.bounds?.x == revision.bounds?.x,
                  "a slightly shifted redraw keeps the saved ID and uses the new words and position")
        let shifted = TranslationPipeline.applyingCorrections(restored, corrections: [merged])
        let retry = try TranslationPipeline.run(runner: CommandRunner(), corrections: [merged],
            recognize: { _ in shifted },
            translate: { _, _, _ in throw AppError.message("redrawn selection submitted to provider") },
            preview: { _, _, _ in })
        let updatedRect = revision.bounds?.rect(in: canvas.bounds.size)
        try check(updatedRect != edit.bounds?.rect(in: canvas.bounds.size)
                  && shifted.blocks.map(\.id) == [edit.location]
                  && shifted.blocks.first?.bounds.rect(in: canvas.bounds.size) == updatedRect
                  && retry.translation.dialogues.first?.bounds?.rect(in: canvas.bounds.size) == updatedRect,
                  "the stored OCR snapshot and retry both keep the redrawn rectangle instead of jumping to its old position")
        let automatic = Dialogue.recognized(block, text: "老师不来")
        var automaticEdit = automatic
        automaticEdit.bounds = revision.bounds
        let detected = OCRPage(blocks: [block], skippedCount: 0, elapsed: 0)
        let rebound = TranslationPipeline.applyingCorrections(detected, corrections: [automaticEdit])
        try check(rebound.blocks.first?.bounds.x == block.bounds.x,
                  "machine-detected balloons still use current OCR geometry instead of a saved edit's old position")
        try check(BubbleCorrection.mergingSelection(revision, with: [automatic]).location == revision.location
                  && BubbleCorrection.mergingSelection(regions[1], with: saved).location == regions[1].location,
                  "automatic IDs and partially overlapping hand selections remain independent")

        // Older snapshots can list one region among both readable and skipped
        // blocks and can repeat another skipped ID. Preserve each real region once.
        var readable = block
        readable.readingOrder = 1
        let recovered = OCRBlock(id: "first", text: "", bounds: DialogueBounds(x: 20, y: 10, width: 200, height: 100),
                                 readingOrder: 0)
        let stale = OCRBlock(id: readable.id, text: "", bounds: readable.bounds, readingOrder: 1)
        let missing = OCRBlock(id: "last", text: "", bounds: DialogueBounds(x: 40, y: 800, width: 200, height: 100),
                               readingOrder: 2)
        let legacy = OCRPage(blocks: [readable], skippedCount: 4, elapsed: 0,
                             skippedBlocks: [recovered, stale, recovered, missing])
        let clean = TranslationPipeline.applyingCorrections(legacy, corrections: [])
        try check(clean.blocks.map(\.text) == [readable.text] && clean.skippedCount == 2
                  && clean.correctionBlocks.map(\.id) == ["first", "detected", "last"],
                  "older repeated and already-readable skipped IDs do not inflate the count or replace readable text")
        let repaired = try BubbleCorrection.edited(Dialogue.recognized(recovered, text: ""),
                                                   source: "もう帰る", translation: "我先回去了")
        let result = try TranslationPipeline.run(runner: CommandRunner(), corrections: [repaired],
            recognize: { ready in ready(legacy); return legacy },
            translate: { request, context, _ in
                guard request.blocks.map(\.id) == ["detected"] && context.blocks.map(\.id) == ["first", "detected"] else {
                    throw AppError.message("duplicate, unreadable or already repaired block submitted")
                }
                return PageTranslation(summary: "", dialogues: [automatic], notes: "")
            }, preview: { _, _, _ in })
        let reapplied = TranslationPipeline.applyingCorrections(result.recognition, corrections: [repaired])
        try check(result.translation.dialogues.map(\.location) == ["first", "detected"]
                  && result.translation.ocrSkippedCount == 1 && result.translation.untranslatedCount == 0
                  && reapplied.skippedCount == 1 && reapplied.skippedBlocks?.map(\.id) == ["last"]
                  && reapplied.correctionBlocks.map(\.id) == ["first", "detected", "last"],
                  "repairing a duplicate skipped entry and replaying the correction consume only one real omission")
        try check(BubbleCorrection.keepDraft(("先生は来ない", "老师今天不来了"), for: edit, recognizedSource: edit.original),
                  "same OCR keeps an unsaved draft")
        try check(!BubbleCorrection.keepDraft((edit.original, "老师不来"), for: edit, recognizedSource: "先生が来る"),
                  "changed OCR cannot reuse a stale translation")
    }
}
