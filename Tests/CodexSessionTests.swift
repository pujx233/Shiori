import Foundation

// Compile with the application sources except the entry points. Uses a local protocol
// stub: no network requests, login state, or subscription quota are involved.
@main
struct CodexSessionTests {
    static func main() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("shiori-rpc-tests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let stub = root.appendingPathComponent("server.py")
        let script = #"""
        #!/usr/bin/env python3
        import json, sys, time, os
        from pathlib import Path
        with (Path(__file__).parent / "starts").open("a") as f: f.write(str(os.getpid()) + "\n")
        def emit(value):
            print(json.dumps(value, ensure_ascii=False), flush=True)
        def result(req, value):
            emit({'id': req['id'], 'result': value})
        def delta(thread, value):
            emit({'method':'item/agentMessage/delta', 'params':{'threadId':thread,'itemId':'message','delta':value}})
        thread = None
        for line in sys.stdin:
            req = json.loads(line)
            method = req['method']; p = req.get('params', {})
            with (Path(__file__).parent / "calls").open("a") as f: f.write(method + "\n")
            delay = Path(__file__).parent / ('delay-' + method.replace('/', '-'))
            if delay.exists():
                delay.rename(delay.with_name("waiting"))
                time.sleep(1.5)
            if method == 'initialize': result(req, {})
            elif method == 'account/read': result(req, {'account': {'type':'chatgpt'}})
            elif method == 'model/list': result(req, {'data':[{'model':'model-a','displayName':'Model A','serviceTiers':[{'id':'priority','name':'Fast'}],'inputModalities':['text'],'supportedReasoningEfforts':[{'reasoningEffort':'low'}]}], 'nextCursor':None})
            elif method == 'config/read': result(req, {'config': {'mcp_servers': {'sample': {}}}})
            elif method == 'thread/start':
                assert p['ephemeral'] and p['model'] in ['model-a', 'model-b']
                assert p['baseInstructions'] and p['developerInstructions'] == ''
                assert p['isolatedDynamicTools'] is True and p['dynamicTools'] == []
                assert p['environments'] == [] and p['allowProviderModelFallback'] is False
                assert p['config']['mcp_servers']['sample']['enabled'] is False
                assert p['config']['web_search'] == 'disabled' and p['config']['project_doc_max_bytes'] == 0
                assert p['sandbox'] == 'read-only' and p['approvalPolicy'] == 'never'
                settings = (p['model'], p['serviceTier'], p['config']['model_reasoning_effort'])
                thread = 'thread-' + str(req['id'])
                result(req, {'thread': {'id': thread}, 'isolatedDynamicTools': True})
            elif method == 'turn/start':
                prompt = p['input'][0]['text']
                assert p['threadId'] == thread and (p['model'], p['serviceTierForTurn'], p['effort']) == settings
                assert p['serviceTierForTurn'] == ('priority' if prompt == 'fast' else 'default')
                assert p['effort'] == ('high' if prompt == 'high' else 'low')
                if prompt.startswith('逐条翻译'):
                    result(req, {'turn': {'id':'turn'}})
                    repair = '请补译或重新拆分' in prompt
                    requested = json.loads(prompt.splitlines()[-1])
                    schema = p['outputSchema']
                    fields = [item['id'] for item in requested]
                    (Path(__file__).parent / 'last-prompt').write_text(prompt)
                    assert schema['type'] == 'object' and schema['additionalProperties'] is False
                    assert schema['properties']['status']['enum'] == ['ok','partial','refused','unreadable']
                    assert schema['required'] == fields + ['message', 'status']
                    assert all(schema['properties'][k] == {'type':'string'} for k in fields)
                    marker = Path(__file__).parent / 'repair'
                    if repair:
                        assert len(requested) == 1 and requested[0]['text'] == '雨ですね' and 'おはよう' in prompt
                        if not marker.exists():
                            marker.touch()
                            delta(thread, '{"status":"ok","message":"","1":"临时预览"')
                            emit({'method':'turn/completed','params':{'threadId':thread,'turn':{'status':'failed','error':{'message':'offline'}}}})
                            continue
                    payload = {'status':'ok','message':'','1':'下雨了' if repair else '早上好'}
                    if len(fields) == 2:
                        payload.update({'status':'partial','2':'  '})
                    payload = json.dumps(payload,ensure_ascii=False)
                    emit({'method':'item/completed','params':{'threadId':thread,'item':{'type':'agentMessage','text':payload}}})
                    emit({'method':'turn/completed','params':{'threadId':thread,'turn':{'status':'completed'}}})
                    continue
                if prompt == 'disconnect': sys.exit(0)
                result(req, {'turn': {'id':'turn'}})
                if prompt == 'fragmented':
                    payload = json.dumps({'b1':'有"引号"和🌧', 'b2':'下雨了', 'message':'', 'status':'ok'}, ensure_ascii=False)
                    for char in payload: delta(thread, char)
                    emit({'method':'item/completed','params':{'threadId':thread,'item':{'type':'agentMessage','text':payload}}})
                    emit({'method':'turn/completed','params':{'threadId':thread,'turn':{'status':'completed'}}})
                    continue
                delta('old-page', '{"status":"ok","message":"","b1":"旧页"}')
                prefix = '{"status":"ok","message":"","b1":"早上好"'
                delta(thread, prefix)
                if prompt == 'disconnect-active': sys.exit(0)
                if prompt == 'slow': continue
                if prompt == 'fail':
                    emit({'method':'turn/completed','params':{'threadId':thread,'turn':{'status':'failed','error':{'message':'network error'}}}})
                    continue
                suffix = ',"b2":"下雨了"}'
                delta(thread, suffix)
                emit({'method':'item/completed','params':{'threadId':thread,'item':{'type':'agentMessage','text':prefix+suffix}}})
                emit({'method':'turn/completed','params':{'threadId':thread,'turn':{'status':'completed'}}})
            elif 'id' in req: result(req, {})
        """#
        try script.write(to: stub, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: stub.path)
        let session = CodexSession(executable: stub, directory: root)
        defer { session.shutdown() }
        let options = TranslationOptions(model: "model-a", effort: "low")
        let bounds = DialogueBounds(x: 0, y: 0, width: 100, height: 100)
        let ocr = OCRPage(blocks: [OCRBlock(id: "b1", text: "おはよう", bounds: bounds),
                                   OCRBlock(id: "b2", text: "雨ですね", bounds: bounds)], skippedCount: 0, elapsed: 0)
        func run(_ prompt: String, runner: CommandRunner = CommandRunner()) throws -> TranslationReply {
            try session.translate(prompt: prompt, instructions: "Translate", schema: [:], options: options, runner: runner, onText: { _ in })
        }
        func check(_ value: Bool, _ message: String) throws {
            guard value else { throw AppError.message("FAIL: " + message) }
            print("PASS: " + message)
        }
        try check(TranslationStream.reply(#"{"01":"甲","\u0030\u0031":"乙","message":"","status":"ok"}"#, final: true) == nil,
                  "escaped duplicate IDs cannot collapse into one translation")
        try check(TranslationStream.reply(#"{"01":"甲","02":"中"#, final: true) == nil &&
                  TranslationStream.reply(#"{"01":"甲"}"#, final: true) == nil,
                  "truncated or status-free final replies cannot commit")
        try check(TranslationStream.reply(#"{"01":"甲","02":"中"#)?.translations.first?.text == "甲",
                  "streams hold back incomplete strings")
        let blank = TranslationReply.Item(id: "b2", text: " \n ")
        let good = TranslationReply.Item(id: "b1", text: "早上好")
        let partialReply = TranslationReply(status: "partial", message: "", translations: [good, blank])
        let some = try partialReply.resolve(ocr: ocr, allowIncomplete: true)
        try check(some.dialogues.map(\.translation) == ["早上好"] && some.untranslatedCount == 1,
                  "a blank partial item does not discard other confirmed translations")
        for (reply, allow) in [
            (partialReply, false),
            (TranslationReply(status: "refused", message: "", translations: [good, blank]), true),
            (TranslationReply(status: "partial", message: "", translations: [good, blank, blank]), true),
            (TranslationReply(status: "partial", message: "", translations: [good, .init(id: "foreign", text: "")]), true)
        ] {
            try check((try? reply.resolve(ocr: ocr, allowIncomplete: allow)) == nil,
                      "partial handling still rejects strict blanks, refusal, duplicate and foreign IDs")
        }
        func calls() throws -> [String] {
            try String(contentsOf: root.appendingPathComponent("calls"), encoding: .utf8)
                .split(separator: "\n").map(String.init)
        }
        let preflight = CommandRunner()
        session.preparePage(instructions: "Translate", options: options, runner: preflight)
        try check(try calls().last == "thread/start" && preflight.codexRequests == 0
                  && preflight.firstRequestAt == nil && preflight.firstTranslationAt == nil,
                  "cold page preparation starts an empty ephemeral thread without translating")
        _ = try run("normal", runner: preflight)
        try check(try calls().filter { $0 == "thread/start" }.count == 1 && preflight.codexRequests == 1,
                  "a prepared page makes exactly one turn on its original thread")
        let empty = CommandRunner()
        session.preparePage(instructions: "Translate", options: options, runner: empty)
        empty.cancel()
        session.discardPreparation(for: empty)
        _ = try run("normal")
        try check(try calls().filter { $0 == "thread/start" }.count == 3 && empty.codexRequests == 0,
                  "an abandoned preparation cannot supply another page or issue a turn")
        let catalog = try session.models()
        try check(catalog.first?.slug == "model-a" && catalog.first?.supported_reasoning_levels?.first?.effort == "low", "model catalog uses the live app-server schema")
        let suite = "shiori-speed-tests-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        CodexSpeed.migrate(defaults)
        try check(!defaults.bool(forKey: CodexSpeed.key), "fast starts off for fresh installs")
        defaults.removeObject(forKey: CodexSpeed.key)
        defaults.set("model-a", forKey: "selectedModel")
        defaults.set(true, forKey: "codexFast.model-a")
        CodexSpeed.migrate(defaults)
        defaults.set("model-b", forKey: "selectedModel")
        CodexSpeed.migrate(defaults)
        try check(defaults.bool(forKey: CodexSpeed.key), "fast follows the active setting across model changes")
        var fast = options
        fast.fast = defaults.bool(forKey: CodexSpeed.key)
        defaults.set(false, forKey: CodexSpeed.key)
        defaults.set("model-a", forKey: "selectedModel")
        CodexSpeed.migrate(defaults)
        try check(!defaults.bool(forKey: CodexSpeed.key), "stale model preferences cannot undo the shared switch")
        try check(fast == options && !options.fast, "delivery speed never invalidates cached translations")
        let cached = try JSONDecoder().decode(TranslationOptions.self, from: JSONEncoder().encode(fast))
        try check(!cached.fast, "cached pages never enable priority")
        var high = options
        high.effort = "high"
        for (prompt, changed) in [("fast", fast), ("high", high)] {
            let runner = CommandRunner()
            let before = try calls().filter { $0 == "thread/start" }.count
            session.preparePage(instructions: "Translate", options: options, runner: runner)
            _ = try session.translate(prompt: prompt, instructions: "Translate", schema: [:], options: changed,
                                      runner: runner, onText: { _ in })
            try check(try calls().filter { $0 == "thread/start" }.count == before + 2 && runner.codexRequests == 1,
                      "changing \(prompt) replaces the prepared thread before its only turn")
        }
        let priority = CommandRunner()
        let startsBeforePriority = try calls().filter { $0 == "thread/start" }.count
        session.preparePage(instructions: "Translate", options: fast, runner: priority)
        _ = try session.translate(prompt: "fast", instructions: "Translate", schema: [:], options: fast, runner: priority, onText: { _ in })
        try check(try calls().filter { $0 == "thread/start" }.count == startsBeforePriority + 1 && priority.codexRequests == 1,
                  "a matching priority thread uses the selected tier and effort in one turn")
        fast.model = "model-b"
        _ = try session.translate(prompt: "fast", instructions: "Translate", schema: [:], options: fast, runner: CommandRunner(), onText: { _ in })
        var counts: [Int] = [], values: [String] = []
        let reply = try session.translate(prompt: "normal", instructions: "Translate", schema: [:], options: options, runner: CommandRunner()) { text in
            if let page = TranslationStream.preview(text, ocr: ocr) {
                counts.append(page.dialogues.count); values += page.dialogues.map(\.translation)
            }
        }
        try check(counts.first == 1 && counts.contains(2) && !values.contains("旧页"), "streaming ignores late events from another page")
        var fragments: [String] = []
        _ = try session.translate(prompt: "fragmented", instructions: "Translate", schema: [:], options: options,
                                  runner: CommandRunner()) { fragments.append($0) }
        try check(fragments.count == 4 &&
                  TranslationStream.preview(fragments[0], ocr: ocr)?.dialogues.map(\.translation) == ["有\"引号\"和🌧"],
                  "one-character deltas decode only complete values and deliver the opening line before the next key")
        try check(try reply.resolve(ocr: ocr).dialogues.count == 2, "streamed final result passes full ID validation")
        try check(try run("normal").resolve(ocr: ocr).dialogues.count == 2, "a warm connection accepts a fresh ephemeral page")
        let cancelled = CommandRunner(), began = Date()
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.25) { cancelled.cancel() }
        do { _ = try run("slow", runner: cancelled); throw AppError.message("FAIL: cancellation ignored") }
        catch is CancellationError { try check(Date().timeIntervalSince(began) < 2, "page cancellation does not wait for process shutdown") }
        try check(try run("normal").resolve(ocr: ocr).dialogues.count == 2, "the page after cancellation completes")
        let starts = try String(contentsOf: root.appendingPathComponent("starts"), encoding: .utf8).split(separator: "\n")
        try check(starts.count == 1, "cancelling one page retains the warm app-server process")
        for prompt in ["disconnect", "disconnect-active", "fail"] {
            do { _ = try run(prompt); throw AppError.message("FAIL: broken stream accepted") }
            catch let error as AppError { try check(!error.localizedDescription.hasPrefix("FAIL"), "broken stream is surfaced without a retry loop: " + prompt) }
            try check(try run("normal").resolve(ocr: ocr).dialogues.count == 2, "the next page reconnects after " + prompt)
        }
        let resources = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("Resources")
        let client = try CodexClient(resources: resources, workspace: root, executableURL: stub)
        defer { client.shutdown() }
        var snapshots: [[String]] = []
        let pageRunner = CommandRunner(), pageStart = Date()
        var firstPreview: Date?
        let attempt = try TranslationPipeline.run(runner: pageRunner, renderPatches: false,
            recognize: { _ in ocr }, translate: { request, context, preview in
                try client.translate(ocr: request, options: options, runner: pageRunner, pageContext: context,
                                     preview: preview).0
            }, preview: { page, _, _ in
                if firstPreview == nil { firstPreview = Date() }
                snapshots.append(page.dialogues.map(\.translation))
            })
        let partial = attempt.translation
        try check(attempt.timings.translationBatches == 1 && attempt.timings.codexRequests == 2,
                  "a single batch counts both the initial turn and a failed repair turn")
        if let sent = pageRunner.firstRequestAt, let answer = pageRunner.firstTranslationAt, let firstPreview {
            try check(pageStart <= sent && sent <= answer && answer <= firstPreview,
                      "the first valid answer is timed before preview and is not reset by automatic repair")
        } else { throw AppError.message("FAIL: missing request/response times") }
        try check(snapshots.contains(["早上好", "临时预览"]) && snapshots.last == ["早上好"]
                  && partial.untranslatedCount == 1 && partial.dialogues.count == 1,
                  "a failed repair retracts its stream without losing confirmed translations")
        let retry = CommandRunner()
        let fixed = try client.translate(ocr: ocr, options: options, runner: retry, seed: partial).0
        try check(retry.codexRequests == 1, "a manual repair counts its own turn only")
        try check(fixed.dialogues.map(\.translation) == ["早上好", "下雨了"] && fixed.untranslatedCount == 0,
                  "retry requests just the missing ID with the other lines as reference")
        try check(retry.firstTranslationAt != nil && retry.firstRequestAt != nil,
                  "a direct, non-streaming caller gets the same transport measurements")

        let firstOnly = OCRPage(blocks: [ocr.blocks[0]], skippedCount: 0, elapsed: 0)
        func priorPrompt() throws -> String {
            _ = try client.translate(ocr: firstOnly, options: options, runner: CommandRunner())
            return try String(contentsOf: root.appendingPathComponent("last-prompt"), encoding: .utf8)
        }
        client.remember(page: fixed, options: options, pageDigest: "page-one")
        try check(try priorPrompt().contains("雨ですね → 下雨了"), "the previous page supplies reference dialogue")
        client.remember(page: PageTranslation(summary: "", dialogues: [
            Dialogue(location: "prior", original: "先輩", translation: "前辈")
        ], notes: ""), options: options, pageDigest: "prior")
        // The saved page can differ from the current recognition. Neither a
        // subset nor the full array of source lines identifies the page.
        let revisedContext = OCRPage(blocks: [ocr.blocks[0], OCRBlock(id: "b2", text: "雨かな", bounds: bounds)],
                                     skippedCount: 0, elapsed: 0)
        _ = try client.translate(ocr: firstOnly, options: options, runner: CommandRunner(),
                                 pageContext: revisedContext, pageDigest: "page-one")
        let prompt = try String(contentsOf: root.appendingPathComponent("last-prompt"), encoding: .utf8)
        try check(prompt.contains("先輩 → 前辈") && prompt.contains("雨かな") && prompt.contains("おはよう")
                  && !prompt.contains("早上好") && !prompt.contains("下雨了") && !prompt.contains("雨ですね"),
                  "a bubble retry keeps prior pages and current sources without feeding back this page's old translation")
        let edited = PageTranslation(summary: "", dialogues: [
            Dialogue(location: "b2", original: "雨だよ", translation: "要下雨了", userEdited: true)
        ], notes: "")
        client.remember(page: edited, options: options, pageDigest: "page-one")
        let revised = try priorPrompt()
        try check(revised.contains("雨だよ → 要下雨了") && !revised.contains("雨ですね"),
                  "correcting both source and translation replaces the old page in memory")
        client.forget(pageDigest: "page-one", options: TranslationOptions(model: "google", effort: "none", provider: .google))
        try check(try !priorPrompt().contains("雨だよ"), "a correction under another provider invalidates the old page")

        // Each server blocks only once. The replacement process is healthy.
        for mode in ["empty", "manual", "shutdown", "opening", "cancel", "superseded", "catalog"] {
            let delayed = try CodexClient(resources: resources, workspace: root, executableURL: stub)
            defer { delayed.shutdown() }
            let waiting = root.appendingPathComponent("waiting")
            try? FileManager.default.removeItem(at: waiting)
            let signal = mode == "opening" ? "initialize" : mode == "catalog" ? "model-list" : "thread-start"
            try Data().write(to: root.appendingPathComponent("delay-" + signal))
            let owner = CommandRunner()
            let release: () -> Void
            if mode == "catalog" {
                DispatchQueue.global().async { _ = try? delayed.models() }
                release = {}
            } else {
                release = mode == "opening" ? delayed.prepareOpening(runner: owner)
                    : delayed.preparePage(options: options, runner: owner)
            }
            let deadline = Date().addingTimeInterval(3)
            while !FileManager.default.fileExists(atPath: waiting.path) && Date() < deadline {
                Thread.sleep(forTimeInterval: 0.005)
            }
            guard FileManager.default.fileExists(atPath: waiting.path) else {
                throw AppError.message("FAIL: delayed preflight did not start")
            }
            let before = Date()
            if mode == "empty" || mode == "manual" {
                var edit = fixed.dialogues[0]
                edit.userEdited = true
                let input = mode == "manual" ? firstOnly : OCRPage(blocks: [], skippedCount: 0, elapsed: 0)
                _ = try TranslationPipeline.run(runner: owner, corrections: [edit], recognize: { _ in input },
                    translate: { _, _, _ in throw AppError.message("FAIL: unexpected translation") },
                    preview: { _, _, _ in })
            }
            if mode == "cancel" { owner.cancel() }
            if mode != "shutdown" && mode != "superseded" { release() }
            if mode != "shutdown" && mode != "opening" {
                let next = CommandRunner()
                _ = try delayed.translate(ocr: firstOnly, options: options, runner: next)
                try check(next.codexRequests == 1, "the next real page uses a single turn after " + mode)
            }
            delayed.shutdown()
            if mode == "shutdown" || mode == "superseded" { release() }
            let elapsed = Date().timeIntervalSince(before)
            try check(elapsed < 1 && owner.isCancelled == (mode == "cancel") && owner.codexRequests == 0,
                      String(format: "unused %@ preparation released in %.3fs, no extra turn", mode, elapsed))
        }
    }
}
