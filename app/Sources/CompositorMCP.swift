import AppKit

/// Saves Compositor's front project through Compositor's own MCP server (compositor-mcp, inside Compositor.app since
/// 1.8.0), for CompositorLink.saveFront. Compared with pressing File › Save, Compositor says whether there is anything
/// to save and answers once the save is written, and no Accessibility permission is needed. It works when the user has
/// turned on Allow MCP control in Compositor's settings; if they never chose, Compositor asks them, once.
///
/// The server is started for one question at a time, over stdin and stdout, and hands it to the running Compositor as
/// a file to open in the background. That would start a Compositor that isn't running, and brings back a closed or
/// minimized window, so the caller makes sure neither is the case. Read from the source of Compositor 1.8.1; 1.8.2
/// to 1.9.2 answer what is asked here the same way (1.8.2's get_project tells more about adjustment layers, which
/// isn't read; 1.9 gave brush_stroke a brush, which isn't used).
@MainActor final class CompositorMCP {
    enum Answer: Equatable {
        case outcome(CompositorLink.SaveOutcome)
        case unavailable  // MCP control is off, or its server can't be used: nothing has been saved
        case silent       // no answer to a question that changes nothing: no save has been asked for
        case unfinished   // refused, as an edit is under way there (a transform, say, which ⌘S would finish and save)
    }

    /// The format from which the skill's sculpt and eye brilliance go in as live layers (KIND_VERSIONS in
    /// retouch_builder.py). Any save in Compositor brings an older project up to its newest format.
    nonisolated static let liveLayersFormat = 19

    private let server: URL
    private let app: URL?
    private let lookTimeout: Int
    private let saveTimeout: Int?
    private let retryDelay: Duration
    private var run: CommandRun?
    private(set) var cancelled = false

    /// `app` is the running Compositor `server` belongs to. Timeouts are in whole seconds, 5 to 300 (the server's own
    /// limits); without a `saveTimeout`, it follows the project's size.
    init(server: URL, app: URL?, lookTimeout: Int = 30, saveTimeout: Int? = nil, retryDelay: Duration = .seconds(1)) {
        self.server = server
        self.app = app
        self.lookTimeout = lookTimeout
        self.saveTimeout = saveTimeout
        self.retryDelay = retryDelay
    }

    /// The server inside a Compositor, if it has one (1.8.0 on).
    nonisolated static func server(in app: URL?) -> URL? {
        guard let server = app?.appendingPathComponent("Contents/MacOS/compositor-mcp"),
              FileManager.default.isExecutableFile(atPath: server.path) else { return nil }
        return server
    }

    /// Stops waiting for Compositor. A save it has already begun goes on there.
    func cancel() {
        cancelled = true
        run?.interrupt()
    }

    // MARK: saving

    private struct Tabs: Decodable {
        struct Tab: Decodable { let id: String; let title: String; let active: Bool }
        let projects: [Tab]
    }
    private struct Document: Decodable {
        struct Layer: Decodable { let id: String }
        let modified: Bool
        let layers: [Layer]
    }
    private struct Manifest: Decodable {
        struct Layer: Decodable { let id: String }
        let version: Int
        let layers: [Layer]
    }

    /// Saves `project` if it is the one in front in Compositor and needs it: it has unsaved changes, or its format
    /// is older than `liveLayersFormat`. Once a save has been asked for, no clear answer means it may still be
    /// under way, so the outcome stops the retouch, rather than another save or the script getting in its way.
    func save(_ project: URL) async -> Answer {
        let manifest = project.appendingPathComponent("manifest.json")
        guard let data = try? Data(contentsOf: manifest),
              let saved = try? JSONDecoder().decode(Manifest.self, from: data) else { return .unavailable }

        let tab: Tabs.Tab
        switch await ask("list_projects", within: lookTimeout) {
        case .result(let data):
            guard let tabs = try? JSONDecoder().decode(Tabs.self, from: data) else { return .unavailable }
            guard let front = tabs.projects.first(where: \.active), CompositorLink.named(front.title, project) else {
                return .outcome(.otherProject)
            }
            tab = front
        case let reply: return Self.looked(reply)
        }

        // MCP tells a project's name, not where it is. Its layers tell it from another of the same name.
        let document: Document
        switch await ask("get_project", ["project_id": tab.id], within: lookTimeout) {
        case .result(let data):
            guard let answer = try? JSONDecoder().decode(Document.self, from: data) else { return .unavailable }
            document = answer
        case let reply: return Self.looked(reply)
        }
        let shown = Set(document.layers.map { $0.id.uppercased() }), onDisk = Set(saved.layers.map { $0.id.uppercased() })
        guard !shown.isDisjoint(with: onDisk) || (shown.isEmpty && onDisk.isEmpty) else { return .outcome(.otherProject) }

        // An older format is worth a save even with no changes, but not when Compositor has yet to load what was last
        // written to the project (other layers, no changes of its own): it would write its old version over that.
        let upgrade = saved.version < Self.liveLayersFormat && shown == onDisk
        if !document.modified && !upgrade {
            // `modified` leaves out an edit still under way (a transform not yet applied), which the preview, changing
            // nothing, is refused for. Then the save below settles what to do.
            switch await ask("preview", ["project_id": tab.id], within: lookTimeout) {
            case .result: return .outcome(.unchanged)
            case .noAnswer: return .silent
            case .refused, .broken: break
            }
        }

        let before = CompositorLink.modificationDate(manifest)
        let timeout = saveTimeout ?? min(300, 60 + CompositorLink.packageBytes(project) / 10_000_000)
        switch await ask("save_project", ["project_id": tab.id], within: timeout) {
        case .result:
            // Answered once written: if this project's file is as it was, a copy of it elsewhere was the one saved.
            return .outcome(CompositorLink.modificationDate(manifest) == before ? .sameName : .saved)
        case .refused(let reason):
            if Self.isOtherProject(reason) { return .outcome(.otherProject) }
            if reason.contains("Finish the current editor operation") { return .unfinished }
            return .outcome(.notSaved(Self.isBusy(reason) ? Self.busyReason : "它说：\(reason)"))
        case .noAnswer, .broken:
            return .outcome(.unanswered)
        }
    }

    private static let busyReason = "它正在处理另一个 MCP 请求（比如别的 AI 应用在操作它）"
    private static func isBusy(_ reason: String) -> Bool { reason.contains("handling another request") }
    private static func isOtherProject(_ reason: String) -> Bool {
        reason.contains("isn't the active tab") || reason.contains("No project has that ID")
    }

    /// What a reply without a result means while only looking, with nothing saved yet.
    private static func looked(_ reply: Reply) -> Answer {
        switch reply {
        case .noAnswer: .silent
        case .refused(let reason) where isBusy(reason): .outcome(.notSaved(busyReason))
        case .refused(let reason) where isOtherProject(reason): .outcome(.otherProject)
        case .refused, .broken, .result: .unavailable
        }
    }

    // MARK: asking

    private enum Reply {
        case result(Data)     // its structured content
        case refused(String)  // Compositor answered that it won't, and why (its ’ as ')
        case noAnswer         // nothing within the time it had, or stopped waiting: whether it was done isn't known
        case broken           // the server ended early, without an answer
    }

    /// Asks again for a few seconds while Compositor is at another request, which it answers without doing anything.
    private func ask(_ tool: String, _ arguments: [String: String] = [:], within timeout: Int) async -> Reply {
        for _ in 0..<3 {
            let reply = await askOnce(tool, arguments, within: timeout)
            guard case .refused(let reason) = reply, Self.isBusy(reason) else { return reply }
            try? await Task.sleep(for: retryDelay)
        }
        return await askOnce(tool, arguments, within: timeout)
    }

    private func askOnce(_ tool: String, _ arguments: [String: String], within timeout: Int) async -> Reply {
        guard !cancelled else { return .noAnswer }
        let messages: [[String: Any]] = [
            ["jsonrpc": "2.0", "id": 1, "method": "initialize",
             "params": ["protocolVersion": "2025-06-18", "capabilities": [String: Any](),
                        "clientInfo": ["name": "retouch-studio", "version": "1.0"]] as [String: Any]],
            ["jsonrpc": "2.0", "method": "notifications/initialized"],
            ["jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": ["name": tool, "arguments": arguments] as [String: Any]],
        ]
        var input = Data()
        for message in messages {
            guard let line = try? JSONSerialization.data(withJSONObject: message) else { return .broken }
            input += line + [0x0A]
        }
        let run = CommandRun(server, ["--timeout", String(timeout)] + (app.map { ["--app", $0.path] } ?? []), input: input)
        self.run = run
        let started = ContinuousClock.now
        let watchdog = Task {  // the server gives up by itself at `timeout`; this is in case it doesn't
            try? await Task.sleep(for: .seconds(timeout + 5))
            if !Task.isCancelled { run.interrupt() }
        }
        var answer: [String: Any]?
        _ = await run.run { line in
            guard let message = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any],
                  message["id"] as? Int == 2 else { return }
            answer = message
        }
        watchdog.cancel()
        self.run = nil

        // A timeout comes as an error like any other, so it is told by the time as well as by its words.
        let late = ContinuousClock.now - started >= .seconds(timeout) - .milliseconds(500)
        guard !cancelled else { return .noAnswer }
        guard let result = answer?["result"] as? [String: Any] else { return late ? .noAnswer : .broken }
        if result["isError"] as? Bool == true {
            let reason = ((result["content"] as? [[String: Any]])?.first?["text"] as? String ?? "")
                .replacingOccurrences(of: "’", with: "'")
            return late || reason.contains("didn't respond") ? .noAnswer : .refused(reason)
        }
        let content = result["structuredContent"] as? [String: Any] ?? [:]
        return .result((try? JSONSerialization.data(withJSONObject: content)) ?? Data())
    }
}
