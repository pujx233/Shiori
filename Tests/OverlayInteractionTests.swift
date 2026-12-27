import AppKit

@main
struct OverlayInteractionTests {
    @MainActor
    static func main() throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        var checks = 0
        func check(_ condition: @autoclosure () -> Bool, _ message: String) throws {
            guard condition() else { throw AppError.message("FAIL: " + message) }
            checks += 1; print("PASS: " + message)
        }
        func image(width: Int, height: Int) -> CGImage {
            let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            context.setFillColor(NSColor.white.cgColor)
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            return context.makeImage()!
        }
        func flagsEvent(_ flags: NSEvent.ModifierFlags, keyCode: UInt16 = 58) -> NSEvent {
            NSEvent.keyEvent(with: .flagsChanged, location: .zero, modifierFlags: flags, timestamp: 0,
                             windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "",
                             isARepeat: false, keyCode: keyCode)!
        }
        func pixels(_ canvas: TranslationCanvas) -> [UInt8] {
            let width = Int(canvas.bounds.width) * 2, height = Int(canvas.bounds.height) * 2
            let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            context.translateBy(x: 0, y: CGFloat(height)); context.scaleBy(x: 2, y: -2)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
            canvas.draw(canvas.bounds)
            NSGraphicsContext.restoreGraphicsState()
            return Array(UnsafeBufferPointer(start: context.data!.assumingMemoryBound(to: UInt8.self), count: width * height * 4))
        }
        func alpha(_ pixels: [UInt8]) -> [UInt8] {
            stride(from: 3, to: pixels.count, by: 4).map { pixels[$0] }
        }
        let canvas = TranslationCanvas(frame: NSRect(x: 0, y: 0, width: 200, height: 180))
        let patch = NSBitmapImageRep(cgImage: image(width: 120, height: 90)).representation(using: .png, properties: [:])!
        let dialogue = Dialogue(location: "one", original: "今日は練習です。", translation: "今天练习。",
                                bounds: DialogueBounds(x: 200, y: 250, width: 600, height: 500),
                                replacementPNG: patch, replacementAllowed: true)
        // The order is the list of successfully fitted items, not a count
        // of all OCR candidates. Time starts at the first actual bubble.
        var burst = BubbleReveal()
        try check(burst.advance([], at: 1) == nil && burst.advance(["b"], at: 8) == nil
                  && burst.hidden.isEmpty, "an empty draft does not delay the first visible bubble")
        let next = burst.advance(["a", "b", "c"], at: 8.01)
        try check(next != nil && burst.hidden == Set(["c"]), "a late opening never hides an earlier preview")
        try check(burst.advance(["a", "b"], at: 8.02) == nil && burst.hidden.isEmpty,
                  "a withdrawn bubble disappears from the schedule immediately")
        let dense = (0..<80).map { "b\($0)" }
        _ = burst.advance(dense, at: 8.03)
        try check(!burst.hidden.contains("b0") && burst.hidden.contains("b79")
                  && burst.advance(dense, at: 8.42) == nil && burst.hidden.isEmpty,
                  "dense snapshots share a single reveal budget")
        try check(burst.advance(dense + ["late"], at: 9) == nil && burst.hidden.isEmpty,
                  "late repairs appear without replaying the reveal")
        var spaced = BubbleReveal()
        for i in 0..<5 {
            let ids = Array(dense.prefix(i+1))
            try check(spaced.advance(ids, at: Double(i)*0.1) == nil && spaced.hidden.isEmpty,
                      "naturally spaced response \(i+1) appears immediately")
        }
        let animation = TranslationCanvas(frame: NSRect(x: 0, y: 0, width: 400, height: 180))
        var lead = dialogue, second = dialogue
        lead.bounds = DialogueBounds(x: 20, y: 150, width: 350, height: 700)
        second.location = "two"
        second.bounds = DialogueBounds(x: 600, y: 150, width: 300, height: 700)
        second.layoutRegions = [DialogueBounds(x: 440, y: 150, width: 500, height: 700)]
        let both = PageTranslation(summary: "", dialogues: [lead, second], notes: "")
        let art = image(width: 400, height: 180)
        var painted = [String]()
        animation.onDraw = { painted = $0 }
        animation.setTranslation(PageTranslation(summary: "", dialogues: [lead], notes: ""), image: art)
        let firstPixels = pixels(animation)
        animation.beginReveal()
        animation.setTranslation(both, image: art)
        try check(pixels(animation) == firstPixels && painted == ["one"],
                  "the first frame paints no mask or glyphs for a later bubble")
        try check(animation.items.last?.paintBounds.contains(CGPoint(x: 180, y: 90)) == true,
                  "dirty bounds include connected text outside the erasure patch")
        animation.finishReveal()
        let finalPixels = pixels(animation)
        try check(finalPixels != firstPixels && painted == ["one","two"],
                  "cancelling the transition restores all ready items in one frame")
        animation.beginReveal()
        animation.setTranslation(both, image: art)
        animation.updateModifierFlags(.option)
        try check(alpha(pixels(animation)).allSatisfy { $0 == 0 }, "Option bypasses a queued reveal")
        animation.updateModifierFlags([])
        try check(pixels(animation) == finalPixels, "releasing Option never replays a pending transition")
        animation.beginReveal()
        animation.setTranslation(both, image: art)
        animation.selecting = true
        _ = pixels(animation)
        try check(painted == ["one","two"], "editing exposes the complete set of fitted items")
        animation.selecting = false
        animation.beginReveal()
        animation.setTranslation(both, image: art)
        RunLoop.main.run(until: Date().addingTimeInterval(0.14))
        try check(pixels(animation) == finalPixels, "the timer reveals the last mask and its text without another preview")
        let start = Date()
        let timing = PageDrawing(began: start)
        var drawTime = start.addingTimeInterval(1)
        canvas.onDraw = { timing.record($0, at: drawTime) }
        let tiny = Dialogue(location: "tiny", original: "待って", translation: "等一下，先听我解释好不好！",
                            bounds: DialogueBounds(x: 5, y: 5, width: 180, height: 111),
                            replacementPNG: patch, replacementAllowed: true)
        canvas.setTranslation(PageTranslation(summary: "", dialogues: [tiny], notes: ""), image: image(width: 200, height: 180))
        _ = pixels(canvas)
        try check(canvas.items.isEmpty && timing.firstDraw == nil, "a 36 x 20 pt layout failure cannot count as a draw")
        canvas.setTranslation(PageTranslation(summary: "", dialogues: [dialogue], notes: ""), image: image(width: 200, height: 180))
        canvas.updateModifierFlags(.option)
        _ = pixels(canvas)
        try check(timing.firstDraw == nil, "looking at the original never starts the draw clock")
        canvas.updateModifierFlags([])
        drawTime = start.addingTimeInterval(2)
        let translated = pixels(canvas)
        drawTime = start.addingTimeInterval(5)
        _ = pixels(canvas)
        let recognition = OCRPage(blocks: [OCRBlock(id: "tiny", text: tiny.original, bounds: tiny.bounds!),
                                           OCRBlock(id: "one", text: dialogue.original, bounds: dialogue.bounds!)],
                                  skippedCount: 0, elapsed: 0)
        let measured = PageResult(options: TranslationOptions(model: "test", effort: "low"), pageDigest: "test",
            translation: PageTranslation(summary: "", dialogues: [tiny, dialogue], notes: ""), elapsed: 5,
            recognition: recognition, drawing: timing)
        let draws = measured.diagnosticTimings["drawSecondsByRegion"] as? [Any]
        try check(timing.firstDraw == 2 && draws?.first is NSNull && draws?.last as? Double == 2
                  && JSONSerialization.isValidJSONObject(measured.diagnosticTimings),
                  "diagnostics keep the first draw of the later balloon and a gap for the missing opener")
        try check(canvas.items.count == 1 && alpha(translated).filter { $0 == 255 }.count > 30_000,
                  "fixture paints the actual erasure patch and translated text")
        canvas.flagsChanged(with: flagsEvent(.option))
        try check(canvas.showOriginal, "Option key-down reveals the original immediately")
        try check(alpha(pixels(canvas)).allSatisfy { $0 == 0 }, "holding Option removes both the erasure patch and translated glyphs")
        try check(canvas.items.count == 1, "original reveal retains the cached translation")
        canvas.flagsChanged(with: flagsEvent([.option, .shift]))
        try check(canvas.showOriginal && alpha(pixels(canvas)).allSatisfy { $0 == 0 }, "adding Shift while holding Option keeps the original visible")
        canvas.flagsChanged(with: flagsEvent(.shift))
        try check(!canvas.showOriginal, "releasing Option restores translation even while Shift remains held")
        try check(pixels(canvas) == translated, "release restores exactly the previous patch and translated pixels")
        canvas.updateModifierFlags([.command, .control, .capsLock])
        try check(!canvas.showOriginal && pixels(canvas) == translated, "unrelated modifier flags never hide translation")

        // This is the same method used by MangaOverlay's timer when its panel is click-through.
        canvas.updateModifierFlags(.option)
        try check(canvas.showOriginal && alpha(pixels(canvas)).allSatisfy { $0 == 0 }, "the normal click-through polling path also reveals the original")
        canvas.updateModifierFlags([])
        try check(!canvas.showOriginal && pixels(canvas) == translated, "polling a released key restores the overlay without a key-up event")
        canvas.flagsChanged(with: flagsEvent(.option, keyCode: 61))
        try check(canvas.showOriginal, "right Option behaves identically to left Option")
        canvas.flagsChanged(with: flagsEvent([], keyCode: 61))
        try check(!canvas.showOriginal && pixels(canvas) == translated, "releasing right Option restores translated pixels")

        canvas.selecting = true; canvas.selectedID = dialogue.location
        let selected = pixels(canvas)
        canvas.flagsChanged(with: flagsEvent(.option))
        let selectedOriginal = alpha(pixels(canvas))
        try check(canvas.showOriginal && canvas.acceptsFirstResponder && canvas.bubbles.count == 1,
                  "reveal does not exit correction mode or discard selectable bubbles")
        try check(selectedOriginal.contains { $0 > 0 } && selectedOriginal.allSatisfy { $0 < 255 },
                  "correction outlines remain visible while opaque translation pixels disappear")
        canvas.flagsChanged(with: flagsEvent([]))
        try check(pixels(canvas) == selected, "release restores the translation and the same selected outline")

        canvas.selecting = false; canvas.selectedID = nil
        let pageImage = image(width: 200, height: 180)
        let first = Dialogue(location: "selection:first", original: "先生は来ない", translation: "老师不来",
                             bounds: dialogue.bounds, replacementAllowed: false)
        let last = Dialogue(location: "selection:last", original: "先生が来る", translation: "老师来了",
                            bounds: dialogue.bounds, replacementAllowed: false)
        let center = CGPoint(x: 100, y: 90)
        func display(_ lines: [Dialogue]) -> [UInt8] {
            canvas.setTranslation(PageTranslation(summary: "", dialogues: lines, notes: ""), image: pageImage)
            return pixels(canvas)
        }
        let onlyLast = display([last])
        var rendered: [String] = []
        canvas.onDraw = { rendered = $0 }
        let overlap = display([first, last, dialogue])
        try check(overlap == onlyLast && rendered == [last.location] && canvas.items.count == 1,
                  "the latest card replaces both an earlier selection and a later OCR patch at the same position")
        try check(canvas.dialogue(at: center)?.location == last.location && canvas.omittedSummary.contains("2 处"),
                  "hit testing, peek and omission count agree with the visible card")
        let candidate = Dialogue(location: "candidate", original: "先生", translation: "",
            bounds: DialogueBounds(x: 450, y: 450, width: 100, height: 100), preserveOriginal: true)
        canvas.setCorrectionCandidates([dialogue, candidate])
        try check(canvas.dialogue(at: center)?.location == last.location,
                  "a small untranslated OCR candidate cannot intercept a click on the card")
        canvas.setCorrectionCandidates([])
        try check(display([dialogue, first]) != onlyLast && canvas.dialogue(at: center)?.location == first.location,
                  "removing the top selection exposes the earlier saved selection")
        try check(display([dialogue]) == translated && canvas.dialogue(at: center)?.location == dialogue.location,
                  "removing all selections restores the original automatic patch and click target")
        canvas.setCorrectionCandidates([candidate])
        try check(canvas.dialogue(at: center)?.location == dialogue.location,
                  "an empty OCR candidate cannot hide an overlapping readable translation from pointer peek")
        canvas.selecting = true
        try check(canvas.dialogue(at: center)?.location == candidate.location,
                  "the same empty candidate remains selectable for manual correction")
        canvas.selecting = false
        canvas.setCorrectionCandidates([])
        let small = OCRBlock(id: "small", text: "待って", bounds: candidate.bounds!, replacementAllowed: false)
        let unreadable = Dialogue.recognized(small, text: "□……□")
        _ = display([dialogue, unreadable])
        try check(canvas.dialogue(at: center)?.location == dialogue.location,
                  "a gap-only balloon with punctuation cannot intercept a readable translation")
        canvas.selecting = true
        try check(canvas.dialogue(at: center)?.location == unreadable.location,
                  "an unreadable balloon can still be selected in edit mode")
        canvas.selecting = false
        _ = display([unreadable])
        try check(canvas.dialogue(at: center) == nil, "a gap-only balloon never opens a placeholder card")
        let partial = Dialogue.recognized(small, text: "等□下")
        _ = display([dialogue, partial])
        try check(canvas.dialogue(at: center)?.location == partial.location,
                  "readable words around a gap remain available even with overlay replacement disabled")
        _ = display([Dialogue.recognized(small, text: "……")])
        try check(canvas.dialogue(at: center)?.translation == "……", "intentional punctuation is not a missing-text placeholder")
        let neighbour = Dialogue(location: "selection:edge", original: "はい", translation: "好",
            bounds: DialogueBounds(x: 770, y: 250, width: 220, height: 500))
        _ = display([neighbour, dialogue])
        try check(canvas.items.count == 2 && canvas.dialogue(at: CGPoint(x: 156, y: 90))?.location == neighbour.location
                  && canvas.dialogue(at: CGPoint(x: 152, y: 90))?.location == dialogue.location,
                  "a small edge overlap keeps both captions and padded hits never override an interior hit")
        let oversized = Dialogue(location: "selection:long", original: "先生", translation: String(repeating: "字", count: 1000),
                                 bounds: dialogue.bounds)
        try check(display([dialogue, oversized]) == translated && canvas.items.first?.location == dialogue.location,
                  "an unrenderable selection cannot erase a readable translation")

        var visibility = MangaOverlay.CorrectionVisibility()
        try check(visibility.accept(readerForeground: false, shioriForeground: true, validated: nil)
                  && !visibility.accept(readerForeground: false, shioriForeground: false, validated: nil),
                  "editing accepts the reader or its editor but not another application")
        visibility.suspend()
        let ticket = visibility.suspendedID
        visibility.suspend()
        try check(ticket != nil && ticket == visibility.suspendedID
                  && !visibility.accept(readerForeground: true, shioriForeground: false, validated: nil),
                  "returning to the reader cannot reuse a capture started before suspension")
        try check(!visibility.accept(readerForeground: false, shioriForeground: true, validated: ticket)
                  && !visibility.accept(readerForeground: false, shioriForeground: false, validated: ticket),
                  "a completed capture cannot restore a card over an unrelated window or over Shiori")
        try check(visibility.accept(readerForeground: true, shioriForeground: false, validated: ticket)
                  && visibility.suspendedID == nil, "the same foreground page restores the suspended editor once")
        visibility.suspend()
        try check(!visibility.accept(readerForeground: true, shioriForeground: false, validated: ticket),
                  "a delayed reply from a previous switch cannot reopen an editor")
        print("\(checks) overlay interaction checks passed")
    }
}
