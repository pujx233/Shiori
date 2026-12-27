import Foundation
import Darwin

enum CodexSpeed {
    static let key = "codexFast"

    // Promote the active model's setting once. Future model changes must not
    // re-enable a mode the user has since turned off.
    static func migrate(_ defaults: UserDefaults) {
        guard defaults.object(forKey: key) == nil else { return }
        let model = defaults.string(forKey: "selectedModel") ?? "gpt-6.1-sol"
        defaults.set(defaults.bool(forKey: key + "." + model), forKey: key)
    }
}

// One official app-server process, with a fresh ephemeral conversation per page.
// Only text/IDs cross this boundary; page geometry and erasure images stay local.
final class CodexSession: @unchecked Sendable {
    // TranslationOptions equality intentionally ignores speed for page caching.
    // A live CLI thread must match the tier and effort used by its turn.
    private struct ThreadSettings: Equatable {
        let model: String
        let effort: String
        let serviceTier: String
        let instructions: String

        init(_ options: TranslationOptions, instructions: String) {
            model = options.model
            effort = options.effort
            serviceTier = options.fast ? "priority" : "default"
            self.instructions = instructions
        }
    }

    private let serial = NSLock()
    private let preparationQueue = DispatchQueue(label: "Shiori.preparePage", qos: .userInitiated)
    private let lifecycle = NSLock()
    private var stopping = false
    private var warming: (owner: CommandRunner, worker: CommandRunner)?
    private var catalogRunner: CommandRunner?
    private let executable: URL
    private let directory: URL
    private var connection: CodexRPC?
    private var prepared: (runner: CommandRunner, settings: ThreadSettings, id: String)?
    private var threadConfig: [String: Any] = [:]

    init(executable: URL, directory: URL) { self.executable = executable; self.directory = directory }
    deinit { shutdown() }

    func shutdown() {
        let (worker, catalog) = lifecycle.withLock {
            stopping = true
            return (warming?.worker, catalogRunner)
        }
        worker?.cancel()
        catalog?.cancel()
        serial.lock(); defer { serial.unlock() }
        prepared = nil; connection?.close(); connection = nil
    }

    // Speculation has its own cancellation token. Releasing an empty or
    // fully corrected page interrupts a pending RPC immediately, without
    // cancelling the successful page or waiting for the session lock.
    func schedulePreparation(for owner: CommandRunner,
                             work: @escaping @Sendable (CommandRunner) -> Void) -> () -> Void {
        let worker = CommandRunner()
        let hook = owner.addCancellationHandler { worker.cancel() }
        let previous = lifecycle.withLock { () -> CommandRunner? in
            guard !stopping else { return worker }
            defer { warming = (owner, worker) }
            return warming?.worker
        }
        previous?.cancel()
        preparationQueue.async { [self] in
            defer {
                owner.removeCancellationHandler(hook)
                lifecycle.withLock { if warming?.worker === worker { warming = nil } }
            }
            if !worker.isCancelled { work(worker) }
            if worker.isCancelled { discardPreparation(for: owner) }
        }
        return { [self] in
            worker.cancel()
            preparationQueue.async { [self] in discardPreparation(for: owner) }
        }
    }

    func prepare() throws {
        serial.lock(); defer { serial.unlock() }
        _ = try connect(runner: CommandRunner())
    }

    func prepareTransport(worker: CommandRunner) throws {
        guard serial.try() else { return }
        defer { serial.unlock() }
        _ = try connect(runner: worker, deadline: Date().addingTimeInterval(3))
    }

    private func connect(runner: CommandRunner, deadline: Date? = nil) throws -> CodexRPC {
        try runner.checkCancellation()
        guard !lifecycle.withLock({ stopping }) else { throw CancellationError() }
        if let connection, connection.isRunning { return connection }
        prepared = nil; connection?.close(); connection = nil
        let rpc = try CodexRPC(executable: executable, directory: directory)
        do {
            _ = try rpc.request("initialize", params: [
                "clientInfo": ["name": "shiori", "title": "Shiori", "version": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"],
                "capabilities": ["experimentalApi": true]
            ], runner: runner, deadline: deadline ?? Date().addingTimeInterval(20))
            try rpc.notify("initialized", params: [:])
            let account = try rpc.request("account/read", params: ["refreshToken": false], runner: runner,
                                          deadline: deadline ?? Date().addingTimeInterval(20))
            guard (account["account"] as? [String: Any])?["type"] as? String == "chatgpt" else {
                throw AppError.configuration("请先在 Codex 中登录 ChatGPT 账号，再重试。")
            }
            let config = try rpc.request("config/read", params: ["includeLayers": false], runner: runner,
                                         deadline: deadline ?? Date().addingTimeInterval(20))["config"] as? [String: Any] ?? [:]
            // Empty tables merge with user config. Explicitly disable each configured
            // MCP server for this translator's thread; never edit the user's settings.
            let servers = config["mcp_servers"] as? [String: Any] ?? [:]
            threadConfig = ["mcp_servers": Dictionary(uniqueKeysWithValues: servers.keys.map { ($0, ["enabled": false]) }),
                            "project_doc_max_bytes": 0, "web_search": "disabled", "notify": []]
            connection = rpc
            return rpc
        } catch { rpc.close(); throw error }
    }

    func models() throws -> [ModelInfo] {
        serial.lock(); defer { serial.unlock() }
        let runner = CommandRunner()
        lifecycle.withLock { catalogRunner = runner }
        defer {
            lifecycle.withLock { catalogRunner = nil }
            // A CLI still producing model/list cannot accept a page promptly.
            if runner.isCancelled { prepared = nil; connection?.close(); connection = nil }
        }
        let rpc = try connect(runner: runner)
        var catalog: [ModelInfo] = [], cursor: String?
        repeat {
            var params: [String: Any] = ["limit": 100, "includeHidden": false]
            if let cursor { params["cursor"] = cursor }
            let reply = try rpc.request("model/list", params: params, runner: runner)
            for item in reply["data"] as? [[String: Any]] ?? [] {
                guard let slug = item["model"] as? String, item["hidden"] as? Bool != true else { continue }
                let modalities = item["inputModalities"] as? [String]
                guard modalities?.contains("text") ?? true else { continue }
                let efforts = (item["supportedReasoningEfforts"] as? [[String: Any]] ?? []).compactMap {
                    ($0["reasoningEffort"] as? String).map { ModelInfo.Effort(effort: $0) }
                }
                catalog.append(ModelInfo(slug: slug, display_name: item["displayName"] as? String ?? slug,
                                         visibility: "list", input_modalities: modalities, supported_reasoning_levels: efforts))
            }
            let next = reply["nextCursor"] as? String
            guard next != cursor else { break }
            cursor = next
        } while cursor != nil
        return catalog
    }

    private func startThread(_ rpc: CodexRPC, settings: ThreadSettings,
                             runner: CommandRunner, deadline: Date = Date().addingTimeInterval(20)) throws -> String {
        var config = threadConfig
        config["model_reasoning_effort"] = settings.effort
        // Ask for no inherited instructions or tools. Keep our explicit tool
        // restrictions for CLI versions that ignore the isolation flag.
        let started = try rpc.request("thread/start", params: [
            "model": settings.model, "modelProvider": "openai", "cwd": directory.path,
            "serviceTier": settings.serviceTier,
            "approvalPolicy": "never", "sandbox": "read-only", "ephemeral": true,
            "baseInstructions": settings.instructions, "developerInstructions": "", "config": config,
            "isolatedDynamicTools": true, "dynamicTools": [],
            "environments": [], "allowProviderModelFallback": false
        ], runner: runner, deadline: deadline)
        guard let id = (started["thread"] as? [String: Any])?["id"] as? String else {
            throw AppError.message("Codex 未能开始翻译。")
        }
        return id
    }

    // Let the CLI establish the connection during OCR. No page text is
    // available here. Only translate() can issue a turn, once text is reviewed.
    func preparePage(instructions: String, options: TranslationOptions, runner: CommandRunner, worker: CommandRunner? = nil) {
        guard serial.try() else { return }
        defer { serial.unlock() }
        let worker = worker ?? runner
        guard prepared == nil, !runner.isCancelled, !worker.isCancelled, runner.codexRequests == 0 else { return }
        let deadline = Date().addingTimeInterval(3)
        do {
            let rpc = try connect(runner: worker, deadline: deadline)
            let settings = ThreadSettings(options, instructions: instructions)
            let id = try startThread(rpc, settings: settings, runner: worker, deadline: deadline)
            prepared = (runner, settings, id)
        } catch {
            connection?.close(); connection = nil
        }
    }

    func discardPreparation(for runner: CommandRunner) {
        serial.lock(); defer { serial.unlock() }
        guard let ready = prepared, ready.runner === runner else { return }
        prepared = nil
        _ = try? connection?.send("thread/unsubscribe", params: ["threadId": ready.id])
    }

    func translate(prompt: String, instructions: String, schema: Any, options: TranslationOptions,
                   runner: CommandRunner, onText: @escaping (String) throws -> Void) throws -> TranslationReply {
        try runner.checkCancellation()
        // An explicit retranslation or editor action takes priority over
        // reserving a thread for a different, as-yet-unseen page.
        let (unrelated, catalog) = lifecycle.withLock {
            (warming?.owner === runner ? nil : warming?.worker, catalogRunner)
        }
        unrelated?.cancel()
        catalog?.cancel()
        while !serial.try() {
            try runner.checkCancellation()
            Thread.sleep(forTimeInterval: 0.015)
        }
        defer { serial.unlock() }
        try runner.checkCancellation()
        let rpc = try connect(runner: runner)
        var threadID: String?, turnID: String?
        var turnFinished = false
        do {
            let settings = ThreadSettings(options, instructions: instructions)
            let ready = prepared?.runner === runner ? prepared : nil
            if ready != nil { prepared = nil }
            let id: String
            if let ready, ready.settings == settings {
                id = ready.id
            } else {
                if let ready { _ = try rpc.send("thread/unsubscribe", params: ["threadId": ready.id]) }
                id = try startThread(rpc, settings: settings, runner: runner)
            }
            threadID = id
            let deadline = Date().addingTimeInterval(180)
            var messageID: String?, text = "", finalText: String?, completed = false
            var boundary = TranslationStream.PairBoundary()
            let receive: ([String: Any]) throws -> Void = { event in
                guard let params = event["params"] as? [String: Any], params["threadId"] as? String == id else { return }
                switch event["method"] as? String {
                case "item/agentMessage/delta":
                    guard let itemID = params["itemId"] as? String, let delta = params["delta"] as? String else { return }
                    if messageID != itemID {
                        messageID = itemID; text = ""
                        boundary = TranslationStream.PairBoundary()
                    }
                    guard text.utf8.count + delta.utf8.count <= 1024 * 1024 else { throw AppError.message("译文超出单页长度限制。") }
                    text += delta
                    // Keys, opening quotes and escaped punctuation cannot add
                    // a bubble. Avoid re-decoding the whole page for each.
                    if boundary.append(delta) { try onText(text) }
                case "item/completed":
                    if let item = params["item"] as? [String: Any], item["type"] as? String == "agentMessage",
                       let value = item["text"] as? String {
                        finalText = value
                        if value != text { try onText(value) }
                    }
                case "turn/completed":
                    guard let turn = params["turn"] as? [String: Any] else { return }
                    turnFinished = true
                    if turn["status"] as? String == "interrupted" { throw CancellationError() }
                    guard turn["status"] as? String == "completed" else {
                        let error = turn["error"] as? [String: Any]
                        throw AppError.translationFailure(error?["message"] as? String ?? "Codex 未完成此页。")
                    }
                    completed = true
                default: break
                }
            }
            let turn = try rpc.request("turn/start", params: [
                "threadId": id, "input": [["type": "text", "text": prompt]],
                "model": settings.model, "effort": settings.effort, "outputSchema": schema,
                "serviceTierForTurn": settings.serviceTier
            ], runner: runner, deadline: deadline, onEvent: receive)
            turnID = (turn["turn"] as? [String: Any])?["id"] as? String
            let interrupt = runner.addCancellationHandler { rpc.wake() }
            defer { runner.removeCancellationHandler(interrupt) }
            while !completed { try receive(rpc.next(runner: runner, deadline: deadline)) }
            try runner.checkCancellation()
            guard let result = TranslationStream.reply(finalText ?? text, final: true) else {
                throw AppError.message("模型没有返回完整译文，请重试。")
            }
            // Unsubscribing releases this ephemeral page without accumulating a reading history.
            _ = try rpc.send("thread/unsubscribe", params: ["threadId": id])
            return result
        } catch {
            if let threadID, rpc.isRunning, turnFinished || (error is CancellationError && turnID != nil) {
                do {
                    if !turnFinished, let turnID {
                        _ = try rpc.send("turn/interrupt", params: ["threadId": threadID, "turnId": turnID])
                    }
                    _ = try rpc.send("thread/unsubscribe", params: ["threadId": threadID])
                    // Late events are filtered by thread ID; a page turn keeps the warm connection.
                } catch { rpc.close(); connection = nil }
            } else { rpc.close(); connection = nil }
            throw error
        }
    }
}

// A bounded stdio JSON-RPC transport. It never connects to the desktop app's
// shared daemon and never reads or copies login credentials itself.
private final class CodexRPC: @unchecked Sendable {
    private let condition = NSCondition()
    private let process = Process()
    private let input = Pipe(), output = Pipe()
    private var pending = Data()
    private var events: [[String: Any]] = []
    private var ended = false
    private var overflow = false
    private var sequence = 0

    var isRunning: Bool { process.isRunning }

    init(executable: URL, directory: URL) throws {
        process.executableURL = executable
        process.currentDirectoryURL = directory
        process.environment = CommandRunner.environment()
        var arguments = ["--no-daemon", "app-server", "--stdio", "-c", "model_provider=\"openai\"",
                         "-c", "web_search=\"disabled\"", "-c", "project_doc_max_bytes=0",
                         "-c", "developer_instructions=\"\"", "-c", "notify=[]"]
        for feature in ["apps", "shell_tool", "multi_agent", "hooks", "remote_plugin", "plugins",
                        "memories", "goals", "skill_search", "sleep_tool"] { arguments += ["--disable", feature] }
        process.arguments = arguments
        process.standardInput = input; process.standardOutput = output; process.standardError = FileHandle.nullDevice
        guard fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else {
            throw AppError.message("无法建立 Codex 数据通道，请重新打开助手。")
        }
        let readFD = output.fileHandleForReading.fileDescriptor
        _ = fcntl(readFD, F_SETFL, fcntl(readFD, F_GETFL) | O_NONBLOCK)
        output.fileHandleForReading.readabilityHandler = { [weak self] _ in
            guard let self else { return }
            self.condition.lock(); defer { self.condition.unlock() }
            guard !self.ended else { return }
            var bytes = [UInt8](repeating: 0, count: 65536)
            let count = Darwin.read(readFD, &bytes, bytes.count)
            if count < 0 && (errno == EAGAIN || errno == EINTR) { return }
            if count <= 0 { self.ended = true; self.condition.broadcast(); return }
            self.pending.append(contentsOf: bytes.prefix(count))
            while let newline = self.pending.firstIndex(of: 10) {
                let line = self.pending.prefix(upTo: newline)
                if let event = try? JSONSerialization.jsonObject(with: line) as? [String: Any] {
                    let method = event["method"] as? String
                    if event["id"] != nil || ["item/agentMessage/delta", "item/completed", "turn/completed"].contains(method) {
                        self.events.append(event)
                    }
                }
                self.pending.removeSubrange(...newline)
            }
            if self.pending.count > 2 * 1024 * 1024 || self.events.count > 2048 { self.overflow = true; self.pending.removeAll(); self.events.removeAll() }
            self.condition.broadcast()
        }
        do { try process.run() } catch { output.fileHandleForReading.readabilityHandler = nil; throw error }
    }

    func close() {
        output.fileHandleForReading.readabilityHandler = nil
        try? input.fileHandleForWriting.close()
        if process.isRunning {
            process.terminate()
            // Do not make a new page wait for the CLI's shutdown grace period.
            let child = process
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1) {
                if child.isRunning { kill(child.processIdentifier, SIGKILL) }
            }
        }
        condition.lock(); ended = true; events.removeAll(); pending.removeAll()
        try? output.fileHandleForReading.close()
        condition.broadcast(); condition.unlock()
    }

    private func write(_ object: [String: Any]) throws {
        var data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        data.append(10)
        try input.fileHandleForWriting.write(contentsOf: data)
    }
    func notify(_ method: String, params: [String: Any]) throws { try write(["method": method, "params": params]) }
    func send(_ method: String, params: [String: Any]) throws -> Int {
        sequence += 1
        try write(["id": sequence, "method": method, "params": params])
        return sequence
    }
    func wake() {
        condition.lock(); condition.broadcast(); condition.unlock()
    }
    func next(runner: CommandRunner, deadline: Date) throws -> [String: Any] {
        while true {
            try runner.checkCancellation()
            guard Date() < deadline else { throw AppError.message("这页翻译超时，已停止。翻页后会继续。") }
            condition.lock()
            if overflow { condition.unlock(); throw AppError.message("Codex 返回的数据过多，已停止此页。") }
            if !events.isEmpty {
                let event = events.removeFirst(); condition.unlock()
                if event["method"] != nil, let id = event["id"] {
                    // Translation needs no tools, approvals, or interactive prompts.
                    try write(["id": id, "error": ["code": -32601, "message": "This translation client does not support tool requests."]])
                    throw AppError.message("Codex 请求了翻译之外的操作，已停止此页。")
                }
                return event
            }
            if ended || !process.isRunning { condition.unlock(); throw AppError.message("Codex 连接已中断，请重试此页。") }
            if !runner.isCancelled { _ = condition.wait(until: min(deadline, Date().addingTimeInterval(0.25))) }
            condition.unlock()
        }
    }
    func request(_ method: String, params: [String: Any], runner: CommandRunner,
                 deadline: Date = Date().addingTimeInterval(20),
                 onEvent: ([String: Any]) throws -> Void = { _ in }) throws -> [String: Any] {
        try runner.checkCancellation()
        guard Date() < deadline else { throw AppError.message("这页翻译超时，已停止。翻页后会继续。") }
        let id = try send(method, params: params)
        if method == "turn/start" { runner.recordRequest(.codex) }
        let interrupt = runner.addCancellationHandler { [weak self] in self?.wake() }
        defer { runner.removeCancellationHandler(interrupt) }
        while true {
            let event = try next(runner: runner, deadline: deadline)
            if event["id"] as? Int == id {
                if let error = event["error"] as? [String: Any] {
                    throw AppError.translationFailure(error["message"] as? String ?? "Codex 请求失败。")
                }
                return event["result"] as? [String: Any] ?? [:]
            }
            try onEvent(event)
        }
    }
}

// The wire format is a flat JSON object. Every bubble has a required string
// property so no array position or ordering assumption can shift translations.
enum TranslationStream {
    // The schema permits only top-level string values. This scanner only
    // locates complete pairs. JSONDecoder still validates the entire prefix.
    struct PairBoundary {
        private var quoted = false, escaped = false, value = false
        private(set) var count = 0
        private(set) var end = 0
        private var offset = 0

        @discardableResult mutating func append(_ chunk: String) -> Bool {
            let before = count
            for byte in chunk.utf8 {
                offset += 1
                if quoted {
                    if escaped { escaped = false }
                    else if byte == 92 { escaped = true }
                    else if byte == 34 {
                        quoted = false
                        if value {
                            end = offset
                            count += 1
                            value = false
                        }
                    }
                } else if byte == 34 { quoted = true }
                else if byte == 58 { value = true }
            }
            return count > before
        }
    }

    static func schema(ids: [String]) -> [String: Any] {
        var properties: [String: Any] = ["status": ["type": "string", "enum": ["ok", "partial", "refused", "unreadable"]],
                                         "message": ["type": "string"]]
        for id in ids { properties[id] = ["type": "string"] }
        return ["type": "object", "additionalProperties": false, "properties": properties,
                "required": ids + ["message", "status"]]
    }

    static func preview(_ text: String, ocr: OCRPage) -> PageTranslation? {
        guard let value = reply(text) else { return nil }
        return try? value.resolve(ocr: ocr, allowIncomplete: true)
    }

    static func reply(_ text: String, final: Bool = false) -> TranslationReply? {
        guard !text.isEmpty, text.utf8.count <= 1024 * 1024 else { return nil }
        var boundary = PairBoundary()
        guard boundary.append(text) else { return nil }
        // Decode complete string pairs only. Count their keys separately because
        // JSONDecoder collapses duplicate keys, including escaped equivalents.
        var data = Data(text.utf8.prefix(final ? text.utf8.count : boundary.end))
        if !final { data.append(125) }
        guard var pairs = try? JSONDecoder().decode([String: String].self, from: data),
              pairs.count == boundary.count else { return nil }
        let status = pairs.removeValue(forKey: "status")
        let message = pairs.removeValue(forKey: "message")
        if final && (status == nil || message == nil) { return nil }
        return TranslationReply(status: status ?? "partial", message: message ?? "",
                                translations: pairs.map { .init(id: $0.key, text: $0.value) })
    }
}
