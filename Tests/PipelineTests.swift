import AppKit
import Foundation

@main
struct PipelineTests {
    static func main() throws {
        var count = 0
        func check(_ value: @autoclosure () -> Bool, _ label: String) throws {
            guard value() else { throw AppError.message("FAIL: " + label) }
            count += 1; print("PASS: " + label)
        }
        let bounds = DialogueBounds(x: 10, y: 10, width: 100, height: 100)
        let draft = OCRPage(blocks: [OCRBlock(id: "a", text: "おはよう", bounds: bounds, replacementAllowed: false)], skippedCount: 1, elapsed: 0)
        let patch = Data([1, 2, 3])
        let final = OCRPage(blocks: [OCRBlock(id: "a", text: "おはよう", bounds: bounds, replacementPNG: patch, replacementAllowed: true)], skippedCount: 1, elapsed: 0)
        let started = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var previews: [PageTranslation] = []
        let result = try TranslationPipeline.run(runner: CommandRunner(), recognize: { ready in
            ready(draft)
            guard started.wait(timeout: .now() + 2) == .success else { throw AppError.message("Translation waited for repairs") }
            lock.lock(); let early = previews.count; lock.unlock()
            try check(early == 0, "unfinished repairs never reach the overlay")
            return final
        }, translate: { page, _, preview in
            let translated = PageTranslation(summary: "", dialogues: [Dialogue.recognized(page.blocks[0], text: "早上好")], notes: "", skippedCount: 1, ocrSkippedCount: 1)
            preview(translated); started.signal()
            return translated
        }, preview: { page, _, _ in lock.lock(); previews.append(page); lock.unlock() })
        try check(result.0.dialogues.first?.replacementPNG == patch, "early translation binds final background patches")
        try check(result.0.skippedCount == 1 && result.0.untranslatedCount == 0, "OCR omissions retain their own count")
        try check(result.1.firstResult != nil, "first render candidate is timed after geometry is ready")
        try check(previews.allSatisfy { $0.dialogues.first?.replacementAllowed == true }, "all previews use repaired geometry")
        let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 2,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 8, bitsPerPixel: 32)!
        for (index, value) in [UInt8](arrayLiteral: 0, 0, 0, 0, 255, 255, 255, 255,
                                     255, 255, 255, 255, 0, 0, 0, 0).enumerated() {
            bitmap.bitmapData![index] = value
        }
        let validPatch = bitmap.representation(using: .png, properties: [:])!
        let safe = OCRBlock(id: "safe", text: "おはよう", bounds: bounds, replacementPNG: validPatch, replacementAllowed: true)
        let pending = OCRBlock(id: "pending", text: "こんにちは", bounds: bounds, replacementAllowed: false)
        let open = OCRBlock(id: "open", text: "ざわざわ", bounds: bounds, replacementPNG: validPatch,
                            replacementAllowed: true, textStyle: "outlinedDark")
        let mixed = OCRPage(blocks: [safe, pending, open], skippedCount: 1, elapsed: 0)
        var repairedPending = pending; repairedPending.replacementPNG = validPatch; repairedPending.replacementAllowed = true
        let repaired = OCRPage(blocks: [safe, repairedPending, open], skippedCount: 1, elapsed: 0)
        let allText = PageTranslation(summary: "", dialogues: zip(mixed.blocks, ["早安", "你好", "沙沙"]).map {
            Dialogue.recognized($0.0, text: $0.1)
        }, notes: "")
        let firstVisible = DispatchSemaphore(value: 0)
        var mixedPreviews: [PageTranslation] = []
        let fast = try TranslationPipeline.run(runner: CommandRunner(), recognize: { ready in
            ready(mixed)
            guard firstVisible.wait(timeout: .now() + 2) == .success else { throw AppError.message("Safe balloon waited for complex background") }
            lock.lock(); let early = mixedPreviews; lock.unlock()
            try check(!early.isEmpty && early.allSatisfy { $0.dialogues.map(\.location) == ["safe"] }, "only a verified closed-balloon PNG appears before complex repairs")
            try check(early[0].skippedCount == 3 && early[0].ocrSkippedCount == 1, "unready backgrounds remain pending without losing OCR omissions")
            Thread.sleep(forTimeInterval: 0.04)
            return repaired
        }, translate: { _, _, preview in preview(allText); return allText }, preview: { page, _, _ in
            lock.lock(); mixedPreviews.append(page); lock.unlock(); firstVisible.signal()
        })
        try check(fast.0.dialogues.count == 3 && fast.0.untranslatedCount == 0, "final repairs add remaining backgrounds without losing early text")
        try check(fast.1.ocr <= fast.1.firstResult! && fast.1.firstResult! < fast.1.ocrCompletion!,
                  "final repairs cannot overwrite the time when text became available")
        var broken = safe; broken.replacementPNG = Data([1, 2, 3])
        var missing = safe; missing.replacementPNG = nil
        try check(!TranslationPipeline.earlyPatchIsReady(broken) && !TranslationPipeline.earlyPatchIsReady(missing)
                  && !TranslationPipeline.earlyPatchIsReady(open), "missing, damaged and open-background patches cannot enable a draft preview")
        let cancelledEarly = CommandRunner(), earlyShown = DispatchSemaphore(value: 0)
        var cancelPreviews = 0
        do {
            _ = try TranslationPipeline.run(runner: cancelledEarly, recognize: { ready in
                ready(mixed)
                guard earlyShown.wait(timeout: .now() + 2) == .success else { throw AppError.message("No early preview") }
                cancelledEarly.cancel(); return repaired
            }, translate: { _, _, preview in
                preview(allText); Thread.sleep(forTimeInterval: 0.08); preview(allText); return allText
            }, preview: { _, _, _ in lock.lock(); cancelPreviews += 1; lock.unlock(); earlyShown.signal() })
            throw AppError.message("FAIL: cancelled early pipeline succeeded")
        } catch is CancellationError {
            try check(cancelPreviews == 1, "cancelled early page suppresses late translation and final geometry previews")
        }
        let wrong = OCRPage(blocks: [OCRBlock(id: "a", text: "違うページ", bounds: bounds)], skippedCount: 0, elapsed: 0)
        try check(TranslationPipeline.bind(result.0, to: wrong).dialogues.isEmpty, "different OCR text cannot inherit an old translation")
        var invoked = false
        let empty = try TranslationPipeline.run(runner: CommandRunner(), recognize: { _ in OCRPage(blocks: [], skippedCount: 2, elapsed: 0) }, translate: { _, _, _ in invoked = true; return result.0 }, preview: { _, _, _ in })
        try check(!invoked && empty.0.skippedCount == 2, "empty OCR never makes a network request")
        let cancelled = CommandRunner()
        do {
            _ = try TranslationPipeline.run(runner: cancelled, recognize: { _ in cancelled.cancel(); return final }, translate: { _, _, _ in throw AppError.message("Must not run") }, preview: { _, _, _ in })
            throw AppError.message("FAIL: cancelled pipeline succeeded")
        } catch is CancellationError { try check(true, "cancellation prevents translation launch") }
        let failed = CommandRunner()
        do {
            _ = try TranslationPipeline.run(runner: failed, recognize: { ready in
                ready(draft)
                let deadline = Date().addingTimeInterval(2)
                while !failed.isCancelled && Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
                try failed.checkCancellation()
                throw AppError.message("Repairs were not cancelled on translation failure")
            }, translate: { _, _, _ in throw AppError.configuration("Service denied") }, preview: { _, _, _ in })
            throw AppError.message("FAIL: service error succeeded")
        } catch let error as AppError {
            try check(error.needsUserAction && error.localizedDescription == "Service denied", "service failure cancels repairs and preserves the original error")
        }
        func page(_ blocks: [OCRBlock], skipped: Int = 0) -> OCRPage {
            OCRPage(blocks: blocks, skippedCount: skipped, elapsed: 0)
        }
        func block(_ id: String, _ text: String) -> OCRBlock {
            OCRBlock(id: id, text: text, bounds: bounds, replacementPNG: validPatch, replacementAllowed: true)
        }
        func translated(_ page: OCRPage) -> PageTranslation {
            PageTranslation(summary: "", dialogues: page.blocks.map { Dialogue.recognized($0, text: "译：" + $0.text) }, notes: "")
        }
        func wait(_ semaphore: DispatchSemaphore, _ label: String) throws {
            guard semaphore.wait(timeout: .now() + 2) == .success else { throw AppError.message("FAIL: " + label) }
        }
        var openDraft = page([open])
        let png64 = validPatch.base64EncodedString()
        let confirmed = ["open": png64]
        var unfinished = openDraft
        unfinished.pendingRegions = 1
        try check(!unfinished.attachPatches(closed: [:], open: confirmed), "an opening cannot consume overlap approvals")
        var noOverlay = openDraft
        noOverlay.textOnly = true
        try check(!noOverlay.attachPatches(closed: [:], open: confirmed), "text-only recognition ignores patch messages")
        var skippedArtwork = page([], skipped: 1)
        skippedArtwork.skippedBlocks = [open]
        try check(!skippedArtwork.attachPatches(closed: confirmed, open: confirmed), "unreadable artwork never gains a draft erasure")
        try check(!openDraft.attachPatches(closed: confirmed, open: ["open": validPatch.prefix(32).base64EncodedString()])
                  && !TranslationPipeline.earlyPatchIsReady(openDraft.blocks[0]),
                  "a closed update and a truncated open PNG cannot authorize an embedded draft image")
        try check(openDraft.attachPatches(closed: [:], open: confirmed)
                  && TranslationPipeline.earlyPatchIsReady(openDraft.blocks[0])
                  && !openDraft.attachPatches(closed: [:], open: confirmed),
                  "a verified open patch is accepted exactly once")
        var tampered = openDraft.blocks[0]
        tampered.replacementPNG = patch
        let persisted = try JSONDecoder().decode(OCRPage.self, from: JSONEncoder().encode(openDraft))
        try check(!TranslationPipeline.earlyPatchIsReady(tampered) && !TranslationPipeline.earlyPatchIsReady(persisted.blocks[0]),
                  "an open patch approval cannot be reused for other bytes or survive serialization")
        var waiting = open
        waiting.replacementAllowed = false
        waiting.replacementPNG = nil
        let another = OCRBlock(id: "other", text: "おやすみ", bounds: bounds, replacementAllowed: false, textStyle: "outlinedLight")
        var updates = page([waiting, another])
        var editedOpen = Dialogue.recognized(open, text: "沙沙")
        editedOpen.userEdited = true
        var editPreviews: [Bool] = []
        let textPending = DispatchSemaphore(value: 0), finishText = DispatchSemaphore(value: 0)
        let editedPage = try TranslationPipeline.run(runner: CommandRunner(), corrections: [editedOpen], recognize: { ready in
            ready(updates)
            try wait(textPending, "translation starts before an edited mask is available")
            try check(updates.attachPatches(closed: [:], open: confirmed), "first open mask delivered")
            ready(updates)
            try check(updates.attachPatches(closed: [:], open: ["open": png64, "other": png64]), "next open mask delivered")
            ready(updates)
            try check(editPreviews == [false, true],
                      "a saved edit becomes drawable without new text and an untranslated patch does not trigger another layout")
            finishText.signal()
            return updates
        }, translate: { source, _, _ in
            textPending.signal()
            try wait(finishText, "allow remaining dialogue to complete")
            return translated(source)
        }, preview: { value, timings, _ in
            guard timings.ocrCompletion == nil, value.dialogues.count == 1 else { return }
            editPreviews.append(value.dialogues[0].replacementAllowed == true)
        })
        try check(editedPage.timings.translationBatches == 1 && editedPage.translation.dialogues.map(\.translation) == ["沙沙", "译：おやすみ"],
                  "patch updates preserve manual text and cannot launch another translation")
        let first = block("first", "早い")
        let second = block("second", "後から")
        let send = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        var requests: [[String]] = []
        let whole = page([first, second], skipped: 2)
        let singleRequest = try TranslationPipeline.run(runner: CommandRunner(), renderPatches: false,
            recognize: { ready in
                ready(whole)
                try wait(send, "whole-page translation starts before background repairs")
                release.signal()
                return whole
            }, translate: { input, context, preview in
                requests.append(input.blocks.map(\.id))
                guard context.blocks.count == 2 else { throw AppError.message("Missing context") }
                preview(translated(input)); send.signal()
                try wait(release, "allow the whole-page request to finish")
                return translated(input)
            }, preview: { _, _, _ in })
        try check(requests == [["first", "second"]] && singleRequest.timings.translationBatches == 1,
                  "final text reaches one request in page reading order")
        try check(singleRequest.translation.ocrSkippedCount == 2
                    && singleRequest.translation.untranslatedCount == 0, "OCR omissions remain separate from translation omissions")

        var opening = page([first])
        opening.pendingRegions = 1
        let earlySent = DispatchSemaphore(value: 0), restSent = DispatchSemaphore(value: 0)
        var splitRequests: [[String]] = [], splitPreviews: [PageTranslation] = []
        let split = try TranslationPipeline.run(runner: CommandRunner(), recognize: { ready in
            ready(opening)
            try wait(earlySent, "opening begins before all OCR is complete")
            try check(lock.withLock { splitPreviews.last?.untranslatedCount == 1 }, "opening cannot claim the whole page")
            ready(whole)
            try wait(restSent, "remaining text does not wait for the opening response")
            return whole
        }, translate: { input, context, preview in
            lock.withLock { splitRequests.append(input.blocks.map(\.id)) }
            if context.pendingRegions != nil {
                preview(translated(input)); earlySent.signal()
                try wait(release, "concurrent remaining request")
                return translated(input)
            }
            guard context.blocks.count == 2 else { throw AppError.message("Lost complete page context") }
            preview(translated(input)); restSent.signal(); release.signal()
            // The final reply retracts only this batch's preview.
            return translated(page([]))
        }, preview: { value, _, _ in lock.withLock { splitPreviews.append(value) } })
        try check(splitRequests == [["first"], ["second"]] && split.timings.translationBatches == 2,
                  "opening and rest receive disjoint IDs exactly once")
        try check(split.translation.dialogues.map(\.location) == ["first"] && split.translation.untranslatedCount == 1
                  && splitPreviews.last?.dialogues.map(\.location) == ["first"], "batch withdrawal cannot erase a different response")
        try check(split.timings.firstRequest! <= split.timings.ocr && split.timings.ocr <= split.timings.ocrCompletion!,
                  "opening, all text, and all patches have separate timing")
        for problem in [AppError.message("Disconnected"), .configuration("Quota exhausted")] {
            let confirmed = DispatchSemaphore(value: 0)
            var snapshots: [[String]] = []
            let partial = try TranslationPipeline.run(runner: CommandRunner(), recognize: { ready in
                ready(opening)
                try wait(confirmed, "opening reply committed")
                return whole
            }, translate: { input, context, preview in
                if context.pendingRegions != nil { return translated(input) }
                preview(translated(input))
                throw problem
            }, preview: { value, _, _ in
                snapshots.append(value.dialogues.map(\.location))
                confirmed.signal()
            })
            let key = PageKey(digest: "page", options: TranslationOptions(model: "fixture", effort: "low"))
            let entry = PageResult(options: key.options, pageDigest: key.digest, translation: partial.translation,
                                   elapsed: 1, state: .interrupted, recognition: partial.recognition)
            try check(snapshots.contains(["first", "second"]) && snapshots.last == ["first"]
                      && entry.translation.untranslatedCount == 1 && entry.translation.ocrSkippedCount == 2
                      && !entry.isReusable && entry.retrySeed(for: key, matching: whole)?.dialogues.map(\.location) == ["first"],
                      "a failed second batch retracts its preview but keeps the confirmed opening for a targeted retry")
            try check(entry.translation.notes == problem.localizedDescription
                      && entry.translation.pauseReason == (problem.needsUserAction ? problem.localizedDescription : nil),
                      "only a service denial pauses reading after a confirmed opening")
        }
        let withdrawn = DispatchSemaphore(value: 0)
        let restOnly = try TranslationPipeline.run(runner: CommandRunner(), recognize: { ready in
            ready(opening)
            try wait(withdrawn, "failed opening withdrawn while OCR is still running")
            return whole
        }, translate: { input, context, preview in
            if context.pendingRegions == nil { return translated(input) }
            preview(translated(input))
            throw AppError.message("Lost opening")
        }, preview: { value, _, _ in if value.dialogues.isEmpty { withdrawn.signal() } })
        try check(restOnly.translation.dialogues.map(\.location) == ["second"] && restOnly.translation.untranslatedCount == 1,
                  "an early transport failure cannot discard the remaining batch")
        let paused = DispatchSemaphore(value: 0)
        let denied = try TranslationPipeline.run(runner: CommandRunner(), recognize: { ready in
            ready(opening)
            try wait(paused, "a denied opening repair returns its confirmed text")
            return whole
        }, translate: { input, _, _ in
            var value = translated(input)
            value.pauseReason = "Quota exhausted"
            return value
        }, preview: { value, _, _ in if value.pauseReason != nil { paused.signal() } })
        let restoredPage = try JSONDecoder().decode(PageTranslation.self, from: JSONEncoder().encode(denied.translation))
        try check(denied.timings.translationBatches == 1 && denied.translation.untranslatedCount == 1
                  && denied.translation.pauseReason != nil && restoredPage.pauseReason == nil,
                  "a service pause prevents a later batch and is never serialized")
        do {
            _ = try TranslationPipeline.run(runner: CommandRunner(), recognize: { ready in ready(opening); return whole },
                translate: { input, _, preview in
                    preview(translated(input))
                    throw AppError.message("Both failed")
                }, preview: { _, _, _ in })
            throw AppError.message("FAIL: two failed streams became a partial page")
        } catch let error as AppError {
            try check(error.localizedDescription == "Both failed", "two failed batches leave no confirmed translation")
        }
        do {
            _ = try TranslationPipeline.run(runner: CommandRunner(), recognize: { ready in ready(opening); return whole },
                translate: { input, context, _ in
                    guard context.pendingRegions != nil else { throw CancellationError() }
                    return translated(input)
                }, preview: { _, _, _ in })
            throw AppError.message("FAIL: a cancelled split request became a partial page")
        } catch is CancellationError { try check(true, "a page turn still cancels the whole split request") }
        for invalid in [opening, page([block("first", "違う")]), page([second])] {
            do {
                _ = try TranslationPipeline.run(runner: CommandRunner(), recognize: { ready in ready(opening); return invalid },
                    translate: { input, _, _ in translated(input) }, preview: { _, _, _ in })
                throw AppError.message("FAIL: accepted changed or unfinished opening")
            } catch let error as AppError {
                try check(!error.localizedDescription.hasPrefix("FAIL"), "partial, missing or changed opening cannot complete a page")
            }
        }

        let startedChange = DispatchSemaphore(value: 0)
        do {
            _ = try TranslationPipeline.run(runner: CommandRunner(), recognize: { ready in
                ready(whole)
                try wait(startedChange, "validated text begins translation")
                return page([block("first", "誤った別の原文"), second])
            }, translate: { input, _, _ in
                startedChange.signal(); return translated(input)
            }, preview: { _, _, _ in })
            throw AppError.message("FAIL: changed final text reused the old request")
        } catch let error as AppError {
            try check(error.localizedDescription.contains("叠层内容不一致"), "patch-only completion rejects unexpected changed text")
        }

        var incompletePreviews: [PageTranslation] = []
        let incomplete = try TranslationPipeline.run(runner: CommandRunner(),
            recognize: { _ in whole },
            translate: { input, _, preview in
                preview(translated(input))
                return translated(page([first]))
            }, preview: { value, _, _ in incompletePreviews.append(value) })
        try check(incomplete.translation.untranslatedCount == 1
                    && incompletePreviews.last?.dialogues.map(\.location) == [first.id],
                  "an omitted provider final withdraws its streaming result and leaves the page incomplete")

        do {
            _ = try TranslationPipeline.run(runner: CommandRunner(), recognize: { _ in page([first, first]) },
                translate: { _, _, _ in throw AppError.message("Should not start translating duplicate IDs") },
                preview: { _, _, _ in })
            throw AppError.message("FAIL: duplicate OCR ids succeeded")
        } catch let error as AppError {
            try check(error.localizedDescription.contains("重复气泡"), "duplicate final IDs fail before a network request")
        }
        var manual = Dialogue.recognized(block("first", "人工確認"), text: "手动译文□")
        manual.userEdited = true
        var restored = Dialogue.recognized(second, text: "旧译文")
        restored.preserveOriginal = true; restored.userRestoredOriginal = true
        var absent = Dialogue.recognized(block("absent", "別の頁"), text: "不在本页")
        absent.userEdited = true
        let automatic = block("auto", "確認しました")
        var manualDraft = first; manualDraft.replacementPNG = nil; manualDraft.replacementAllowed = false
        let current = page([first, second, automatic])
        let corrected = try TranslationPipeline.run(runner: CommandRunner(), corrections: [manual, restored, absent],
            recognize: { ready in
                ready(page([manualDraft, second, automatic])); return current
            }, translate: { input, context, _ in
                guard input.blocks.map(\.id) == ["auto"], context.blocks.first?.text == manual.original else {
                    throw AppError.message("Invalid correction/context")
                }
                return translated(input)
            }, preview: { _, _, _ in })
        let rebound = corrected.translation.dialogues.first
        try check(rebound?.original == manual.original && rebound?.translation == manual.translation
                    && rebound?.replacementPNG == validPatch && rebound?.uncertainRanges == manual.uncertainRanges,
                  "manual correction uses current pixels while preserving the edited text and uncertainty")
        try check(corrected.translation.dialogues.count == 3
                    && corrected.translation.dialogues[1].userRestoredOriginal == true,
                  "restored originals stay visible and absent corrections cannot add a region")
        let manualOnly = try TranslationPipeline.run(runner: CommandRunner(), corrections: [manual],
            recognize: { _ in page([first]) },
            translate: { _, _, _ in throw AppError.message("Manual regions do not need a request") },
            preview: { _, _, _ in })
        try check(manualOnly.timings.translationBatches == 0 && manualOnly.translation.dialogues.first?.userEdited == true,
                  "a page containing only manual corrections completes locally")

        var missed = block("first", "")
        missed.readingOrder = 0
        var later = second
        later.readingOrder = 1
        var missedLast = block("last", "")
        missedLast.readingOrder = 2
        let omissions = OCRPage(blocks: [later], skippedCount: 2, elapsed: 0, skippedBlocks: [missed, missedLast])
        try check(omissions.correctionBlocks.map(\.id) == ["first", "second", "last"],
                  "unreadable regions remain selectable in reading order")
        let recovered = try TranslationPipeline.run(runner: CommandRunner(), corrections: [manual],
            recognize: { ready in ready(omissions); return omissions },
            translate: { input, context, _ in
                guard input.blocks.map(\.id) == ["second"], context.blocks.map(\.text) == [manual.original, second.text]
                else { throw AppError.message("Sent an unreadable or manually translated region") }
                return translated(input)
            }, preview: { _, _, _ in })
        try check(recovered.recognition.skippedBlocks?.map(\.id) == ["last"]
                  && recovered.translation.dialogues.map(\.location) == ["first", "second"]
                  && recovered.translation.ocrSkippedCount == 1 && recovered.translation.untranslatedCount == 0
                  && recovered.timings.translationBatches == 1,
                  "manual recovery rebinds an omission without retranslating or consuming other omissions")
        let again = TranslationPipeline.applyingCorrections(recovered.recognition, corrections: [manual])
        try check(again.skippedCount == 1 && again.hasSameText(as: recovered.recognition),
                  "reapplying a saved edit does not subtract the same region twice")
        let blank = OCRPage(blocks: [], skippedCount: 1, elapsed: 0, skippedBlocks: [missed])
        let local = try TranslationPipeline.run(runner: CommandRunner(), recognize: { _ in blank },
            translate: { _, _, _ in throw AppError.message("Unconfirmed regions must stay local") },
            preview: { _, _, _ in })
        try check(local.recognition.correctionBlocks.count == 1 && local.timings.codexRequests == 0,
                  "an entirely unreadable page still offers a local correction target")
        var keepOriginal = manual
        keepOriginal.userRestoredOriginal = true
        keepOriginal.preserveOriginal = true
        let restoredBlank = TranslationPipeline.applyingCorrections(blank, corrections: [keepOriginal])
        try check(restoredBlank.skippedCount == 0 && restoredBlank.blocks.first?.text == manual.original,
                  "restoring a corrected balloon keeps its confirmed text on the next recognition")

        func scope(_ raw: String) -> ReadingScope { ReadingScope(windowID: 5, documentURL: URL(string: raw)!) }
        try check(scope("https://shonenjumpplus.com/episode/42?page=1#viewer") == scope("https://shonenjumpplus.com/episode/42?page=8"), "known episode pagination stays in scope")
        try check(scope("https://shonenjumpplus.com/episode/42") != scope("https://shonenjumpplus.com/episode/43"), "other episode pauses automatic reading")
        try check(scope("https://e-hentai.org/s/abc/123-1") == scope("https://e-hentai.org/s/xyz/123-20"), "gallery image keys do not break pagination")
        try check(scope("https://exhentai.org/g/123/token/?p=1") == scope("https://exhentai.org/s/xyz/123-20"),
                  "opening an image after starting at gallery thumbnails keeps reading enabled")
        try check(scope("https://e-hentai.org/g/123/token/") != scope("https://e-hentai.org/s/xyz/456-1"),
                  "a different gallery remains outside the original reading session")
        try check(scope("https://exhentai.org/g/123-invalid/token/") != scope("https://exhentai.org/s/xyz/123-1"),
                  "a malformed gallery identifier cannot authorize another reader page")
        try check(scope("https://reader.example/?p=1") != scope("https://reader.example/?p=2"), "unknown query routes remain distinct")
        try check(scope("https://reader.example/#/one") != scope("https://reader.example/#/two"), "SPA fragment routes remain distinct")
        try check(!scope("https://reader.example/").accepts(windowID: 6, documentURL: URL(string: "https://reader.example/")), "another window cannot enter the reading session")
        try check(!scope("https://reader.example/").accepts(windowID: 5, documentURL: nil), "missing browser identity cannot match a known page")
        let legacy = Data(#"{"model":"gpt-6-luna","effort":"low","promptVersion":17,"context":"test"}"#.utf8)
        let old = try JSONDecoder().decode(TranslationOptions.self, from: legacy)
        try check(old.provider == .codex && old.cacheNamespace == "gpt-6-luna|low|zh-Hans|17", "existing Codex settings and caches stay compatible")
        let google = TranslationOptions(model: old.model, effort: old.effort, provider: .google)
        try check(old != google, "translation services never share a cache namespace")
        print("\(count) pipeline/scope checks passed")
    }
}
