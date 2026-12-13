import Foundation

// Compile with Core.swift, OCR.swift and CodexSession.swift. Uses a local protocol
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
            if method == 'initialize': result(req, {})
            elif method == 'account/read': result(req, {'account': {'type':'chatgpt'}})
            elif method == 'model/list': result(req, {'data':[{'model':'model-a','displayName':'Model A','serviceTiers':[{'id':'priority','name':'Fast'}],'inputModalities':['text'],'supportedReasoningEfforts':[{'reasoningEffort':'low'}]}], 'nextCursor':None})
            elif method == 'config/read': result(req, {'config': {'mcp_servers': {'sample': {}}}})
            elif method == 'thread/start':
                assert p['ephemeral'] and p['model'] in ['model-a', 'model-b']
                assert p['config']['mcp_servers']['sample']['enabled'] is False
                assert p['sandbox'] == 'read-only' and p['approvalPolicy'] == 'never'
                thread = 'thread-' + str(req['id'])
                result(req, {'thread': {'id': thread}})
            elif method == 'turn/start':
                prompt = p['input'][0]['text']
                assert p['serviceTierForTurn'] == ('priority' if prompt == 'fast' else 'default')
                if prompt.startswith('逐条翻译'):
                    result(req, {'turn': {'id':'turn'}})
                    repair = '请补译或重新拆分' in prompt
                    requested = json.loads(prompt.splitlines()[-1])
                    schema = p['outputSchema']
                    fields = [item['id'] for item in requested]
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
                    text = '下雨了' if repair else '早上好'
                    payload = json.dumps({'status':'ok','message':'','1':text},ensure_ascii=False)
                    emit({'method':'item/completed','params':{'threadId':thread,'item':{'type':'agentMessage','text':payload}}})
                    emit({'method':'turn/completed','params':{'threadId':thread,'turn':{'status':'completed'}}})
                    continue
                if prompt == 'disconnect': sys.exit(0)
                result(req, {'turn': {'id':'turn'}})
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
        _ = try session.translate(prompt: "fast", instructions: "Translate", schema: [:], options: fast, runner: CommandRunner(), onText: { _ in })
        fast.model = "model-b"
        _ = try session.translate(prompt: "fast", instructions: "Translate", schema: [:], options: fast, runner: CommandRunner(), onText: { _ in })
        var counts: [Int] = [], values: [String] = []
        let reply = try session.translate(prompt: "normal", instructions: "Translate", schema: [:], options: options, runner: CommandRunner()) { text in
            if let page = TranslationStream.preview(text, ocr: ocr) {
                counts.append(page.dialogues.count); values += page.dialogues.map(\.translation)
            }
        }
        try check(counts.first == 1 && counts.contains(2) && !values.contains("旧页"), "streaming ignores late events from another page")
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
        let partial = try client.translate(ocr: ocr, options: options, runner: CommandRunner(),
                                          preview: { snapshots.append($0.dialogues.map(\.translation)) }).0
        try check(snapshots.contains(["早上好", "临时预览"]) && snapshots.last == ["早上好"]
                  && partial.untranslatedCount == 1 && partial.dialogues.count == 1,
                  "a failed repair retracts its stream without losing confirmed translations")
        let fixed = try client.translate(ocr: ocr, options: options, runner: CommandRunner(), seed: partial).0
        try check(fixed.dialogues.map(\.translation) == ["早上好", "下雨了"] && fixed.untranslatedCount == 0,
                  "retry requests just the missing ID with the other lines as reference")
    }
}
