import AppKit

// Compile with the application sources, excluding main.swift and VisionHelperMain.swift.
// No running reader, screen permissions, translation service or model is required.
@main
struct ReadingActionsTests {
    static func main() throws {
        func check(_ condition: Bool, _ label: String) throws {
            guard condition else { throw AppError.message("FAIL: " + label) }
            print("PASS: " + label)
        }
        let options = TranslationOptions(model: "test", effort: "low", context: "work:a")
        func fixture(_ shade: UInt8, corner: UInt8) throws -> CapturedPage {
            let canvas = CGContext(data: nil, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 256,
                                   space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            let pixels = canvas.data!.assumingMemoryBound(to: UInt8.self)
            for i in 0..<(64*64) {
                pixels[i*4] = shade; pixels[i*4+1] = shade; pixels[i*4+2] = shade; pixels[i*4+3] = 255
            }
            pixels[0] = corner
            return try CapturedPage(image: canvas.makeImage()!)
        }
        var tracker = PageTracker()
        let original = try fixture(90, corner: 90), next = try fixture(210, corner: 210)
        let redraw = try fixture(90, corner: 91), change = try fixture(90, corner: 92)
        tracker.adoptFullPage(original); tracker.adoptFullPage(next)
        try check(redraw.digest != original.digest && tracker.matchingCapture(redraw).digest == original.digest,
                  "a sparse one-level colour change can reuse the previous full frame")
        try check(tracker.matchingCapture(change).digest == change.digest,
                  "even a tiny higher contrast change must never inherit another page")
        tracker.reset()
        try check(tracker.matchingCapture(redraw).digest == redraw.digest, "capture matching is session-local")
        let key = PageKey(digest: "one", options: options)
        let bounds = DialogueBounds(x: 10, y: 10, width: 100, height: 100)
        let a = OCRBlock(id: "a", text: "おはよう", bounds: bounds)
        let b = OCRBlock(id: "b", text: "雨ですね", bounds: bounds)
        let page = OCRPage(blocks: [a, b], skippedCount: 0, elapsed: 0)
        let old = PageTranslation(summary: "", dialogues: [Dialogue.recognized(a, text: "旧一"),
                                                            Dialogue.recognized(b, text: "旧二")], notes: "")
        let cached = PageResult(options: options, pageDigest: key.digest, translation: old, elapsed: 1, recognition: page)
        let fresh = PageTranslation(summary: "", dialogues: [Dialogue.recognized(a, text: "早上好")],
                                    notes: "", skippedCount: 1)
        let pending = PendingPagePreview()
        let timing = PageTimings(ocr: 1, codex: 2, firstResult: 3)
        try check(pending.offer((old, timing, .complete)) && !pending.offer((fresh, timing, .complete)),
                  "a burst only schedules one main-thread update")
        try check(pending.take()?.0.dialogues.map(\.translation) == ["早上好"] && pending.take() == nil
                  && pending.offer((old, timing, .complete)), "the newest snapshot wins even when it retracts a line")
        var shown = PageResult(options: options, pageDigest: key.digest, translation: fresh, elapsed: 1,
                               state: .interrupted, recognition: page)
        let action = PageAction.manual(for: shown)
        let retry = action.resolve(for: key, shown: shown, previous: cached)
        try check(action == .retryMissing && retry.cached == nil && !action.forceTranslation,
                  "a manual repair cannot short-circuit to the older complete page")
        try check(retry.confirmed?.retrySeed(for: key, matching: page)?.dialogues.map(\.translation) == ["早上好"],
                  "the current confirmed translation seeds the repair")
        shown.textOnly = true
        let editing = PageAction.read.resolve(for: key, shown: shown, previous: cached)
        try check(editing.cached == nil && editing.confirmed?.id == shown.id
                  && editing.confirmed?.retrySeed(for: key, matching: page)?.dialogues.map(\.translation) == ["早上好"],
                  "preparing a text-only edit seeds the current interrupted revision and never flashes the old complete cache")
        var otherWork = options
        otherWork.context = "work:b"
        let unrelated = PageResult(options: otherWork, pageDigest: key.digest, translation: fresh, elapsed: 1,
                                   textOnly: true, state: .interrupted, recognition: page)
        let returning = PageAction.read.resolve(for: key, shown: unrelated, previous: cached)
        try check(returning.cached?.id == cached.id && returning.confirmed?.id == cached.id,
                  "another work's partial result cannot suppress this work's complete cache for the same pixels")
        var unconfirmed = shown
        unconfirmed.recognition = nil
        try check(PageAction.read.resolve(for: key, shown: unconfirmed, previous: cached).cached?.id == cached.id,
                  "an interrupted preview without final OCR cannot displace the complete page")
        try check(PageAction.read.resolve(for: key, shown: nil, previous: cached).cached?.id == cached.id,
                  "a normal return can still display the most recent complete translation")
        let other = PageKey(digest: "two", options: options)
        try check(action.resolve(for: other, shown: shown, previous: cached).confirmed == nil,
                  "a stale repair cannot translate another page")
        shown.state = .translating
        try check(action.resolve(for: key, shown: shown, previous: cached).confirmed == nil,
                  "an unconfirmed preview cannot supply the retry")
        let skipped = PageTranslation(summary: "", dialogues: [], notes: "", skippedCount: 1, ocrSkippedCount: 1)
        let missed = PageResult(options: options, pageDigest: key.digest, translation: skipped, elapsed: 1)
        try check(PageAction.manual(for: missed) == .rerecognize && PageAction.manual(for: cached) == .retranslate,
                  "the existing menu retries recognition only when recognition needs attention")
    }
}
