import AppKit
import Foundation

// Compile with Core.swift, CodexSession.swift, GoogleTranslation.swift,
// VisionRecognition.swift and OCR.swift.
// Exercises the real per-job file protocol without loading OCR models or capturing a screen.
@main
struct LocalOCRTests {
    static func main() throws {
        if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--hints" {
            guard let image = NSImage(contentsOfFile: CommandLine.arguments[2])?.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
                throw AppError.message("Cannot read image")
            }
            let data = try JSONSerialization.data(withJSONObject: LocalOCR.textHints(in: image) ?? [])
            FileHandle.standardOutput.write(data)
            return
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("shiori-ocr-protocol-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for directory in ["OCR/venv/bin"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(directory), withIntermediateDirectories: true)
        }
        let python = ProcessInfo.processInfo.environment["SHIORI_TEST_PYTHON"] ?? "/Library/Developer/CommandLineTools/usr/bin/python3"
        try FileManager.default.createSymbolicLink(atPath: root.appendingPathComponent("OCR/venv/bin/python").path, withDestinationPath: python)
        for name in LocalOCR.componentPaths {
            let path = root.appendingPathComponent("OCR").appendingPathComponent(name)
            try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data([1]).write(to: path)
        }
        let script = #"""
        import json, sys, time, base64, os
        from pathlib import Path
        root = Path(sys.argv[1]).parent
        if sys.argv[3:] == ['--prepare-reader']:
            with (root/'reader-starts').open('a') as log: log.write('prepare\n')
        if (root/'mode').read_text() == 'broken-pipe':
            os.close(0)
            time.sleep(1)
            sys.exit(0)
        def write(path, value):
            temporary = path.with_suffix('.tmp')
            temporary.write_text(json.dumps(value))
            temporary.replace(path)
        deferred = None
        for line in sys.stdin:
            request = json.loads(line)
            directory = Path(request['directory'])
            if request.get('kind') == 'warmup':
                with (root/'warmups').open('a') as log: log.write('warmup\n')
                continue
            with (root/'jobs').open('a') as log: log.write('job\n')
            (root/'last-job').write_text(str(directory))
            mode = (root/'mode').read_text()
            if request.get('kind') == 'patches':
                assert deferred is not None and not (directory/'page.png').exists()
                assert not request['hintsPending']
                deferred['textOnly'] = False
                deferred['blocks'][0]['replacementAllowed'] = True
                deferred['blocks'][0]['replacementPNG'] = base64.b64encode(b'patch').decode()
                write(directory/'state.json', {'phase':'done','page':deferred})
                with (root/'repairs').open('a') as log: log.write('patches\n')
                deferred = None
                continue
            if request.get('kind') == 'bubble':
                if mode == 'bubble-cancel':
                    while not (directory/'cancel').exists(): time.sleep(.01)
                    write(directory/'state.json', {'phase':'cancelled'})
                else:
                    assert not (directory/'hints.json').exists()
                    write(directory/'state.json', {'phase':'done','text':'' if mode == 'bubble-empty' else '俺が顧問になったからには'})
                continue
            block = {'id':'b1','text':'おはよう','bounds':{'x':10,'y':20,'width':100,'height':200},'replacementAllowed':False}
            draft = {'blocks':[block], 'skippedCount':0, 'elapsed':.1}
            write(directory/'state.json', {'phase':'verifying'})
            while not (directory/'hints.json').exists() and not (directory/'cancel').exists(): time.sleep(.01)
            if (directory/'cancel').exists():
                write(directory/'state.json', {'phase':'cancelled'})
                continue
            hints = json.loads((directory/'hints.json').read_text())
            draft['review'] = 'unavailable' if hints is None else 'complete'
            if mode == 'opening':
                assert request['earlyTranslation'] and request['detectionScope'] == 'test-session'
                write(directory/'opening.json', dict(draft, pendingRegions=1))
                write(directory/'state.json', {'phase':'recognizing','completed':1,'total':2})
                time.sleep(.25)
                draft['blocks'].append(dict(block,id='b2',text='こんにちは'))
            if mode == 'closed-update':
                block['readingOrder'] = 0
                draft['skippedCount'] = 1
                draft['skippedBlocks'] = [dict(block,id='manual',text='',readingOrder=1)]
                draft['blocks'].append(dict(block,id='open',text='ドン',textStyle='outlinedDark',readingOrder=2))
            if mode in ('open-updates', 'open-cancel'):
                draft['blocks'].extend(dict(block, id=name, textStyle='outlinedDark') for name in ('a','b','c'))
            if mode != 'legacy':
                write(directory/'text.json', draft)
                write(directory/'state.json', {'phase':'repairing'})
            if mode == 'closed-update':
                png = base64.b64encode((directory/'page.png').read_bytes()).decode()
                write(directory/'closed.json', {'b1':png, 'manual':png, 'open':png, 'unknown':png})
                deadline = time.monotonic() + 3
                while not (root/'closed-seen').exists() and time.monotonic() < deadline:
                    time.sleep(.01)
                if not (root/'closed-seen').exists():
                    write(directory/'state.json', {'phase':'error','message':'Preview waited for the open patch'})
                    continue
                for item in draft['blocks'] + draft['skippedBlocks']:
                    item.update(replacementPNG=png,replacementAllowed=True)
                write(directory/'state.json', {'phase':'done','page':draft})
                continue
            if mode in ('open-updates', 'open-cancel'):
                png = base64.b64encode((directory/'page.png').read_bytes()).decode()
                first = {'a':png, 'b':'not-base64', 'c':'YnJva2Vu', 'b1':png, 'unknown':png}
                updates = [('open', first), ('closed', {'b1':png, 'c':png}), ('open', dict(first, b=png))]
                for index, (name, value) in enumerate(updates, 1):
                    write(directory/(name+'.json'), value)
                    deadline = time.monotonic()+3
                    while not (root/('seen-'+str(index))).exists() and not (directory/'cancel').exists():
                        if time.monotonic() >= deadline: break
                        time.sleep(.01)
                    if (directory/'cancel').exists():
                        write(directory/'state.json', {'phase':'cancelled'})
                        break
                    if not (root/('seen-'+str(index))).exists():
                        write(directory/'state.json', {'phase':'error','message':'Missing preview '+str(index)})
                        break
                    # Atomic rewrite of identical cumulative data must be a no-op.
                    write(directory/(name+'.json'), value)
                else:
                    for item in draft['blocks']:
                        item.update(replacementPNG=png,replacementAllowed=True)
                    write(directory/'state.json', {'phase':'done','page':draft})
                continue
            if mode == 'cancel':
                while directory.exists() and not (directory/'cancel').exists(): time.sleep(.01)
                if directory.exists(): write(directory/'state.json', {'phase':'cancelled'})
                continue
            if mode == 'normal': time.sleep(.5)
            text_only = not request.get('makePatches', True)
            if not text_only:
                block['replacementAllowed'] = True
                block['replacementPNG'] = base64.b64encode(b'patch').decode()
            page = {'blocks':draft['blocks'], 'skippedCount':0,'elapsed':.6,'textOnly':text_only,'review':draft['review']}
            deferred = page if text_only else None
            write(directory/'state.json', {'phase':'done','retainsPatches':text_only,'page':page})
        """#
        try script.write(to: root.appendingPathComponent("ocr_worker.py"), atomically: true, encoding: .utf8)
        let image = NSImage(size: NSSize(width: 80, height: 80), flipped: false) { rect in
            NSColor.white.setFill(); rect.fill(); return true
        }.cgImage(forProposedRect: nil, context: nil, hints: nil)!
        let page = try CapturedPage(image: image)
        let ocr = try LocalOCR(support: root, resources: root, visionHints: { _, _ in [] })
        defer { ocr.shutdown() }
        func mode(_ value: String) throws {
            try value.write(to: root.appendingPathComponent("mode"), atomically: true, encoding: .utf8)
        }
        func check(_ value: Bool, _ message: String) throws {
            guard value else { throw AppError.message("FAIL: " + message) }
            print("PASS: " + message)
        }
        try mode("normal")
        var callbacks: [OCRPage] = [], readyAt: Date?
        let result = try ocr.recognize(page: page, runner: CommandRunner(), progress: { _ in }, onTextReady: {
            callbacks.append($0); readyAt = Date()
        })
        try check(callbacks.count == 1 && callbacks[0].blocks[0].replacementAllowed == false,
                  "text-ready callback fires once and draft cannot erase source pixels")
        let readerStarts = root.appendingPathComponent("reader-starts")
        try check(!FileManager.default.fileExists(atPath: readerStarts.path), "direct OCR starts without reader preflight")
        try check(Date().timeIntervalSince(readyAt!) > 0.15 && result.blocks[0].replacementPNG == Data("patch".utf8),
                  "text arrives before delayed repairs and final carries repaired pixels")
        var cachedCalls = 0
        _ = try ocr.recognize(page: page, runner: CommandRunner(), progress: { _ in }, onTextReady: { value in
            cachedCalls += 1
            assert(value.blocks[0].replacementPNG != nil)
        })
        let jobs = try String(contentsOf: root.appendingPathComponent("jobs"), encoding: .utf8)
        try check(cachedCalls == 1 && jobs.split(separator: "\n").count == 1, "cache hit emits one complete page without worker job")
        for value in ["fast", "legacy"] {
            try mode(value); callbacks = []
            _ = try ocr.recognize(page: page, runner: CommandRunner(), force: true, progress: { _ in }, onTextReady: { callbacks.append($0) })
            try check(callbacks.count == 1, "fast completion and done-only workers cannot lose or duplicate callback: " + value)
        }
        try mode("opening"); callbacks = []
        let complete = try ocr.recognize(page: page, runner: CommandRunner(), force: true,
            earlyTranslation: true, detectionScope: "test-session", progress: { _ in }, onTextReady: { callbacks.append($0) })
        try check(callbacks.map { $0.blocks.count } == [1, 2] && callbacks.first?.pendingRegions == 1
                  && complete.pendingRegions == nil && ocr.recentRecognition(for: page)?.blocks.count == 2,
                  "only the final reviewed snapshot enters the cache after a streamed opening")
        try mode("closed-update"); callbacks = []
        let manual = Dialogue(location: "manual", original: "はい", translation: "好", userEdited: true)
        let closed = try TranslationPipeline.run(runner: CommandRunner(), corrections: [manual], recognize: { ready in
            try ocr.recognize(page: page, runner: CommandRunner(), force: true, progress: { _ in }, onTextReady: {
                callbacks.append($0)
                ready($0)
            })
        }, translate: { source, _, _ in
            guard source.blocks.map(\.id) == ["b1", "open"] else { throw AppError.message("unexpected request") }
            return PageTranslation(summary: "", dialogues: source.blocks.map { Dialogue.recognized($0, text: "译文") }, notes: "")
        }, preview: { partial, _, _ in
            if partial.dialogues.map(\.location) == ["b1", "manual"],
               partial.dialogues.allSatisfy({ $0.replacementAllowed == true }) {
                try? Data().write(to: root.appendingPathComponent("closed-seen"))
            }
        })
        try check(callbacks.count == 2 && callbacks[0].hasSameText(as: callbacks[1])
                  && callbacks[1].blocks.map(\.replacementAllowed) == [true, false]
                  && callbacks[1].skippedBlocks?.first?.replacementAllowed == true,
                  "one closed patch update preserves text and edits, ignoring unknown IDs and open artwork")
        try check(closed.timings.translationBatches == 1 && closed.translation.untranslatedCount == 0
                  && closed.translation.dialogues.map(\.translation) == ["译文", "好", "译文"]
                  && ocr.recentRecognition(for: page)?.blocks.last?.replacementAllowed == true,
                  "safe dialogue is visible before slow artwork, without retranslating or caching a draft")
        let artwork = try CapturedPage(image: NSImage(size: NSSize(width: 84, height: 80), flipped: false) { bounds in
            NSColor.white.setFill(); bounds.insetBy(dx: 5, dy: 5).fill(); return true
        }.cgImage(forProposedRect: nil, context: nil, hints: nil)!)
        try mode("open-cancel"); callbacks = []
        let cancelOpen = CommandRunner()
        do {
            _ = try ocr.recognize(page: artwork, runner: cancelOpen, progress: { _ in }, onTextReady: { value in
                callbacks.append(value)
                if value.blocks[1].replacementAllowed == true { cancelOpen.cancel() }
            })
            throw AppError.message("FAIL: cancelled open repair was accepted")
        } catch is CancellationError {
            try check(callbacks.count == 2 && ocr.recentRecognition(for: artwork) == nil,
                      "cancellation after an open patch suppresses later snapshots and cache writes")
        }
        try mode("open-updates"); callbacks = []
        let openRunner = CommandRunner()
        var previews: [[String]] = []
        let streamed = try TranslationPipeline.run(runner: openRunner, recognize: { ready in
            try ocr.recognize(page: artwork, runner: openRunner, progress: { _ in }, onTextReady: { value in
                callbacks.append(value)
                ready(value)
            })
        }, translate: { source, _, _ in
            guard source.blocks.map(\.id) == ["b1", "a", "b", "c"] else { throw AppError.message("Invalid patch request") }
            return PageTranslation(summary: "", dialogues: source.blocks.map { Dialogue.recognized($0, text: "译文") }, notes: "")
        }, preview: { partial, timings, _ in
            guard timings.ocrCompletion == nil else { return }
            previews.append(partial.dialogues.map(\.location))
            if ocr.recentRecognition(for: artwork) == nil {
                try? Data().write(to: root.appendingPathComponent("seen-\(previews.count)"))
            }
        })
        try check(previews == [["a"], ["b1", "a"], ["b1", "a", "b"]] && callbacks.count == 4
                  && callbacks.allSatisfy { $0.hasSameText(as: streamed.recognition) },
                  "cumulative open patches coexist with closed patches and reject damaged, unknown and wrong-style IDs")
        try check(streamed.timings.translationBatches == 1 && streamed.timings.firstResult! < streamed.timings.ocrCompletion!
                  && streamed.translation.dialogues.map(\.location) == ["b1", "a", "b", "c"]
                  && ocr.recentRecognition(for: artwork)?.blocks.allSatisfy({ $0.replacementAllowed == true && $0.verifiedOpenPNG == nil }) == true,
                  "streaming open artwork starts one translation and caches only the independent terminal snapshot")
        try mode("cancel")
        let runner = CommandRunner(), began = Date()
        var cancelledCalls = 0
        do {
            _ = try ocr.recognize(page: page, runner: runner, force: true, progress: { _ in }, onTextReady: { _ in
                cancelledCalls += 1; runner.cancel()
            })
            throw AppError.message("FAIL: cancellation ignored")
        } catch is CancellationError {
            try check(cancelledCalls == 1 && Date().timeIntervalSince(began) < 1.5,
                      "cancellation after text-ready does not wait for repair completion")
        }
        try mode("normal")
        _ = try ocr.recognize(page: page, runner: CommandRunner(), force: true, progress: { _ in })
        try check(true, "warm worker accepts the page after cancellation")
        try mode("cancel")
        let beforeVision = CommandRunner()
        let newImage = NSImage(size: NSSize(width: 81, height: 80), flipped: false) { rect in
            NSColor.white.setFill(); rect.fill(); return true
        }.cgImage(forProposedRect: nil, context: nil, hints: nil)!
        let newPage = try CapturedPage(image: newImage)
        let beforeVisionStart = Date()
        var earlyCallbacks = 0
        do {
            _ = try ocr.recognize(page: newPage, runner: beforeVision, force: true, progress: { text in
                if text == "检查文字…" { beforeVision.cancel() }
            }, onTextReady: { _ in earlyCallbacks += 1 })
            throw AppError.message("FAIL: pre-Vision cancellation ignored")
        } catch is CancellationError {
            try check(earlyCallbacks == 0 && ocr.recentRecognition(for: newPage) == nil
                      && Date().timeIntervalSince(beforeVisionStart) < 1.5,
                      "cancellation before Vision still acknowledges the worker and never emits or caches the cancelled page")
        }
        try mode("normal")
        _ = try ocr.recognize(page: newPage, runner: CommandRunner(), force: true, progress: { _ in })
        try check(true, "worker and serial OCR queue remain usable after cancellation before Vision")
        let alreadyCancelled = CommandRunner(); alreadyCancelled.cancel()
        var badCallbacks = 0
        do {
            _ = try ocr.recognize(page: page, runner: alreadyCancelled, progress: { _ in }, onTextReady: { _ in badCallbacks += 1 })
            throw AppError.message("FAIL: cancelled cache request returned")
        } catch is CancellationError {
            try check(badCallbacks == 0, "cancelled cache lookup never emits text")
        }

        try mode("fast")
        let preparationQueue = DispatchQueue(label: "test.ocr.preparation")
        let preparationEntered = DispatchSemaphore(value: 0), preparationCancelled = DispatchSemaphore(value: 0)
        let preparationRelease = DispatchSemaphore(value: 0), preparationFinished = DispatchSemaphore(value: 0)
        let preparation = OCRVisionPreparation(queue: preparationQueue) { runner in
            let token = runner.addCancellationHandler { preparationCancelled.signal() }
            defer { runner.removeCancellationHandler(token); preparationFinished.signal() }
            preparationEntered.signal()
            _ = preparationRelease.wait(timeout: .now() + 4)
        }
        let preparedOCR = try LocalOCR(support: root, resources: root, visionPreparation: preparation, visionHints: { _, _ in [] })
        defer { preparedOCR.shutdown() }
        try preparedOCR.prepare(); try preparedOCR.prepare()
        try check(preparationEntered.wait(timeout: .now() + 2) == .success, "default startup schedules one asynchronous Vision preparation")
        var cancelledBeforeRecognition = false
        _ = try preparedOCR.recognize(page: page, runner: CommandRunner(), progress: { text in
            if text == "检查文字…" { cancelledBeforeRecognition = preparationCancelled.wait(timeout: .now()) == .success }
        })
        try check(cancelledBeforeRecognition && preparationFinished.wait(timeout: .now()) == .timedOut,
                  "first page cancels preparation before Vision without waiting for its completion")
        let hitStart = ProcessInfo.processInfo.systemUptime
        _ = try preparedOCR.recognize(page: page, runner: CommandRunner(), progress: { _ in })
        try check(ProcessInfo.processInfo.systemUptime - hitStart < 0.2,
                  "the same page reuses its in-memory OCR while the old preparation unwinds")
        try check(!FileManager.default.fileExists(atPath: root.appendingPathComponent("warmups").path),
                  "worker startup never queues a dummy detector page")
        try check(try String(contentsOf: readerStarts, encoding: .utf8) == "prepare\n",
                  "repeated startup prepares the reader once and reuses it for the first page")
        preparationRelease.signal(); preparationQueue.sync {}
        try preparedOCR.prepare(prepareVision: true); preparationQueue.sync {}
        try check(preparationEntered.wait(timeout: .now()) == .timedOut, "prepare after real recognition cannot schedule a replacement warmup")
        preparedOCR.shutdown()

        let shutdownQueue = DispatchQueue(label: "test.ocr.preparation.shutdown")
        let shutdownEntered = DispatchSemaphore(value: 0), shutdownCancelled = DispatchSemaphore(value: 0)
        let shutdownRelease = DispatchSemaphore(value: 0), shutdownFinished = DispatchSemaphore(value: 0)
        let shutdownPreparation = OCRVisionPreparation(queue: shutdownQueue) { runner in
            let token = runner.addCancellationHandler { shutdownCancelled.signal() }
            defer { runner.removeCancellationHandler(token); shutdownFinished.signal() }
            shutdownEntered.signal()
            _ = shutdownRelease.wait(timeout: .now() + 4)
        }
        let shutdownOCR = try LocalOCR(support: root, resources: root, visionPreparation: shutdownPreparation)
        try shutdownOCR.prepare(prepareVision: true)
        try check(shutdownEntered.wait(timeout: .now() + 2) == .success, "shutdown test begins with preparation still running")
        shutdownOCR.shutdown()
        try check(shutdownCancelled.wait(timeout: .now()) == .success && shutdownFinished.wait(timeout: .now()) == .timedOut,
                  "shutdown cancels preparation and cleans the worker without joining the warmup")
        shutdownRelease.signal(); shutdownQueue.sync {}

        try mode("normal")
        let reviewAttempt = DispatchSemaphore(value: 0)
        reviewAttempt.signal()
        let recoveringOCR = try LocalOCR(support: root, resources: root, visionHints: { _, _ in
            reviewAttempt.wait(timeout: .now()) == .success ? nil : []
        })
        defer { recoveringOCR.shutdown() }
        let degraded = try recoveringOCR.recognize(page: page, runner: CommandRunner(), progress: { _ in })
        try check(degraded.review == .unavailable && degraded.blocks.count == 1
                    && recoveringOCR.recentRecognition(for: page) == nil,
                  "a detector-only page is visible but is not promoted to recent results")
        let recovered = try recoveringOCR.recognize(page: page, runner: CommandRunner(), progress: { _ in })
        try check(recovered.review == .complete && recoveringOCR.recentRecognition(for: page)?.blocks.count == 1,
                  "retry performs independent review after a degraded result")
        try check(!FileManager.default.fileExists(atPath: root.appendingPathComponent("Recognition").path),
                  "page OCR never creates a persistent results directory")
        recoveringOCR.shutdown()

        try mode("fast")
        let textOnly = try ocr.recognize(page: page, runner: CommandRunner(), force: true,
                                        makePatches: false, progress: { _ in })
        var repeatedRecognition = false
        let reused = try ocr.recognize(page: page, runner: CommandRunner(), makePatches: false,
                                      progress: { _ in repeatedRecognition = true })
        let upgraded = try ocr.recognize(page: page, runner: CommandRunner(), progress: { _ in })
        try check(!repeatedRecognition && textOnly.textOnly == true && reused.textOnly == true && textOnly.review == .complete
                    && textOnly.blocks.allSatisfy { $0.replacementPNG == nil },
                  "text-only recognition stays reusable without falsely claiming erasure patches")
        try check(upgraded.textOnly != true && upgraded.blocks.first?.replacementPNG == Data("patch".utf8),
                  "enabling erasure bypasses the text-only cache")
        try check(FileManager.default.fileExists(atPath: root.appendingPathComponent("repairs").path),
                  "the latest text-only page is repaired without screenshot encoding or new Vision OCR")

        try mode("normal")
        let lateRelease = DispatchSemaphore(value: 0), lateEntered = DispatchSemaphore(value: 0)
        let lateFinished = DispatchSemaphore(value: 0), lateCancelled = DispatchSemaphore(value: 0)
        let lateOCR = try LocalOCR(support: root, resources: root, visionFileHints: { _, imageFile, runner in
            let registration = runner.addCancellationHandler { lateCancelled.signal() }
            defer { runner.removeCancellationHandler(registration); lateFinished.signal() }
            precondition(imageFile.lastPathComponent == "page.png" && FileManager.default.fileExists(atPath: imageFile.path))
            lateEntered.signal()
            _ = lateRelease.wait(timeout: .now() + 4)
            precondition(!FileManager.default.fileExists(atPath: imageFile.path))
            return [["text": "遅れた結果"]]
        })
        defer { lateOCR.shutdown() }
        let lateRunner = CommandRunner(), lateStart = ProcessInfo.processInfo.systemUptime
        do {
            _ = try lateOCR.recognize(page: page, runner: lateRunner, force: true, progress: { text in
                if text == "补充识字…", lateEntered.wait(timeout: .now() + 1) == .success {
                    lateRunner.cancel()
                }
            })
            throw AppError.message("FAIL: pending Vision cancellation ignored")
        } catch is CancellationError {
            try check(lateCancelled.wait(timeout: .now()) == .success
                      && ProcessInfo.processInfo.systemUptime - lateStart < 1.5,
                      "cancelled page returns while Vision is still unwinding")
        }
        let cancelledDirectory = try String(contentsOf: root.appendingPathComponent("last-job"), encoding: .utf8)
        try check(!FileManager.default.fileExists(atPath: cancelledDirectory), "cancelled job directory is removed")
        lateRelease.signal()
        try check(lateFinished.wait(timeout: .now() + 1) == .success, "late Vision result finishes after job cleanup")
        Thread.sleep(forTimeInterval: 0.05)
        try check(!FileManager.default.fileExists(atPath: cancelledDirectory), "late Vision result cannot recreate or write into the removed job")
        lateOCR.shutdown()

        try mode("bubble")
        let unexpectedVision = DispatchSemaphore(value: 0)
        let bubbleOCR = try LocalOCR(support: root, resources: root, visionHints: { _, _ in
            unexpectedVision.signal(); return []
        })
        defer { bubbleOCR.shutdown() }
        let bubbleText = try bubbleOCR.recognizeBubble(page: page, runner: CommandRunner())
        try check(bubbleText == "俺が顧問になったからには" && unexpectedVision.wait(timeout: .now()) == .timedOut,
                  "selected-bubble OCR returns the full crop text without launching Vision")
        try mode("bubble-empty")
        do {
            _ = try bubbleOCR.recognizeBubble(page: page, runner: CommandRunner())
            throw AppError.message("FAIL: empty correction was accepted")
        } catch {
            try check(!error.localizedDescription.hasPrefix("FAIL:"), "empty selected-bubble result is an error and cannot replace the original")
        }
        try mode("bubble-cancel")
        let bubbleRunner = CommandRunner(), bubbleStart = Date()
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) { bubbleRunner.cancel() }
        do {
            _ = try bubbleOCR.recognizeBubble(page: page, runner: bubbleRunner)
            throw AppError.message("FAIL: bubble cancellation ignored")
        } catch is CancellationError {
            try check(Date().timeIntervalSince(bubbleStart) < 1, "selected-bubble cancellation retains the worker acknowledgement contract")
        }
        bubbleOCR.shutdown()

        ocr.shutdown()
        try mode("broken-pipe")
        try ocr.prepare()
        Thread.sleep(forTimeInterval: 0.25)
        do {
            _ = try ocr.recognize(page: page, runner: CommandRunner(), force: true, progress: { _ in })
            throw AppError.message("FAIL: broken input accepted")
        } catch {
            try check(!error.localizedDescription.hasPrefix("FAIL:"), "closed worker input returns an error instead of killing the application")
        }
        try mode("normal")
        _ = try ocr.recognize(page: page, runner: CommandRunner(), force: true, progress: { _ in })
        try check(true, "a broken input connection is cleaned up and the next page restarts its worker")
    }
}
