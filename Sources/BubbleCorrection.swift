import Foundation
import CoreGraphics

enum BubbleCorrection {
    static func selection(from start: CGPoint, to end: CGPoint, in size: CGSize) -> Dialogue? {
        let rect = CGRect(x: min(start.x, end.x), y: min(start.y, end.y),
                          width: abs(end.x - start.x), height: abs(end.y - start.y))
            .intersection(CGRect(origin: .zero, size: size))
        guard !rect.isNull, rect.width >= 8, rect.height >= 8 else { return nil }
        let bounds = DialogueBounds(x: rect.minX * 1000 / size.width, y: rect.minY * 1000 / size.height,
                                    width: rect.width * 1000 / size.width, height: rect.height * 1000 / size.height)
        return Dialogue(location: "selection:" + UUID().uuidString, original: "", translation: "",
                        bounds: bounds, replacementAllowed: false)
    }

    // Redrawing the same selection revises it. A partially overlapping
    // rectangle (or any machine-detected bubble) remains independent.
    static func mergingSelection(_ value: Dialogue, with saved: [Dialogue]) -> Dialogue {
        let size = CGSize(width: 1000, height: 1000)
        guard value.isSelection, value.userRestoredOriginal != true,
              !saved.contains(where: { $0.location == value.location }),
              let rect = value.bounds?.rect(in: size) else { return value }
        for old in saved.reversed() where old.isSelection {
            guard let prior = old.bounds?.rect(in: size) else { continue }
            let overlap = prior.intersection(rect)
            guard !overlap.isNull else { continue }
            let area = overlap.width * overlap.height
            if area >= 0.80 * (rect.width * rect.height + prior.width * prior.height - area) {
                var updated = value
                updated.location = old.location
                return updated
            }
        }
        return value
    }

    static func block(from dialogue: Dialogue, source: String? = nil) throws -> OCRBlock {
        guard let bounds = dialogue.bounds else { throw AppError.message("这个气泡的位置不完整。") }
        let text = (source ?? dialogue.original).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw AppError.message("请填写原文。") }
        return OCRBlock(id: dialogue.location, text: text, bounds: bounds,
                        replacementPNG: dialogue.replacementPNG, replacementAllowed: dialogue.replacementAllowed,
                        textStyle: dialogue.textStyle, layoutBounds: dialogue.layoutBounds,
                        layoutRegions: dialogue.layoutRegions, vertical: dialogue.vertical, fontSize: dialogue.fontSize)
    }

    static func crop(_ dialogue: Dialogue, from page: CapturedPage) throws -> CapturedPage {
        let size = CGSize(width: page.image.width, height: page.image.height)
        guard let rect = dialogue.bounds?.rect(in: size)?.integral,
              rect.width >= 4, rect.height >= 4,
              let image = page.image.cropping(to: rect) else { throw AppError.message("无法读取这个气泡。") }
        return try CapturedPage(image: image)
    }

    static func keepDraft(_ draft: (source: String, translation: String)?, for original: Dialogue,
                          recognizedSource: String) -> Bool {
        guard let draft, draft.source == recognizedSource,
              !draft.translation.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        return draft.translation != original.translation || draft.source != original.original
            || canReuseTranslation(original, recognizedSource: recognizedSource)
    }

    static func canReuseTranslation(_ dialogue: Dialogue, recognizedSource: String) -> Bool {
        recognizedSource == dialogue.original && dialogue.userRestoredOriginal != true && !dialogue.needsReview
            && TranslationReply.usable(source: recognizedSource, translated: dialogue.translation)
    }

    static func edited(_ dialogue: Dialogue, source: String, translation: String) throws -> Dialogue {
        let value = translation.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { throw AppError.message("请填写译文，或选择恢复原图。") }
        var edited = Dialogue.recognized(try block(from: dialogue, source: source), text: value)
        edited.userEdited = true
        return edited
    }

    static func restored(_ dialogue: Dialogue) -> Dialogue {
        var value = dialogue
        value.preserveOriginal = true
        value.userRestoredOriginal = true
        value.userEdited = true
        return value
    }

    static func replacing(_ dialogue: Dialogue, in page: PageTranslation, order: [String],
                          wasSkipped: Bool = false) -> PageTranslation {
        let existed = page.dialogues.contains { $0.location == dialogue.location }
        var items = page.dialogues.filter { $0.location != dialogue.location } + [dialogue]
        let indexes = Dictionary(order.enumerated().map { ($0.element, $0.offset) }, uniquingKeysWith: { a, _ in a })
        items.sort { (indexes[$0.location] ?? Int.max) < (indexes[$1.location] ?? Int.max) }
        // skippedCount contains both OCR omissions and missing translations.
        // Recovering one OCR region must not consume an unrelated missing translation.
        let ocrSkipped = page.ocrSkippedCount.map { max(0, $0 - (wasSkipped && !existed ? 1 : 0)) }
        return PageTranslation(summary: page.summary, dialogues: items, notes: page.notes,
                               skippedCount: max(ocrSkipped ?? 0, page.skippedCount - (existed || dialogue.isSelection ? 0 : 1)),
                               ocrSkippedCount: ocrSkipped)
    }
}
