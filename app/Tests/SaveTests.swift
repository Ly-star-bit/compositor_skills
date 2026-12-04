// Saving through Compositor's MCP before a retouch (CompositorMCP), against a stand-in for compositor-mcp: a script
// that speaks its protocol and answers as each case says. Nothing is opened and Compositor isn't involved.
// Offline, some seconds; built and run by Tests/run.sh with the app's sources (all but App.swift).
import AppKit
import Foundation

@main
enum SaveTests {
    nonisolated(unsafe) static var failures = 0

    static func expect<T: Equatable>(_ actual: T, _ expected: T, _ what: String) {
        if actual == expected { print("  ok    \(what)") } else {
            print("  FAIL  \(what)\n        got      \(actual)\n        expected \(expected)")
            failures += 1
        }
    }

    /// Answers like compositor-mcp 1.8.1 and 1.8.2 (whose get_project fills in an adjustment layer's own settings).
    /// case.json beside it says how; every call is noted in calls.txt.
    static let standIn = #"""
    #!/usr/bin/python3 -I
    import json, os, sys, time
    here = os.path.dirname(os.path.abspath(__file__))
    case = json.load(open(here + "/case.json"))
    timeout = float(sys.argv[sys.argv.index("--timeout") + 1])
    def note(text): open(here + "/calls.txt", "a").write(text + "\n")
    def error(text): return {"isError": True, "content": [{"type": "text", "text": text}]}
    def result(value): return {"content": [{"type": "text", "text": json.dumps(value)}], "structuredContent": value}
    for line in sys.stdin:
        message = json.loads(line)
        if "id" not in message: continue
        if message["method"] == "initialize":
            note("hello " + message["params"]["clientInfo"]["name"])
            answer = {"protocolVersion": message["params"]["protocolVersion"], "capabilities": {"tools": {}},
                      "serverInfo": {"name": "compositor", "version": "1.0.0"}}
        else:
            tool, arguments = message["params"]["name"], message["params"]["arguments"]
            note(tool + (" " + arguments["project_id"] if "project_id" in arguments else ""))
            how = case.get(tool)
            if isinstance(how, list): how = how.pop(0) if len(how) > 1 else how[0]; json.dump(case, open(here + "/case.json", "w"))
            if how == "hang": time.sleep(timeout); answer = error("Compositor didn’t respond. Check for an open dialog.")
            elif how == "stuck": time.sleep(600)
            elif how == "die": sys.exit(3)
            elif how == "garbage": print("not JSON", flush=True); sys.exit(0)
            elif isinstance(how, str): answer = error(how)
            elif tool == "list_projects":
                answer = result({"projects": [
                    {"id": "T0", "title": "Other", "active": not case.get("active", True), "modified": True, "has_document": True},
                    {"id": "T1", "title": case.get("title", "Anna"), "active": case.get("active", True), "modified": case["modified"], "has_document": True}]})
            elif tool == "get_project":
                answer = result({"id": "T1", "title": "Anna", "modified": case["modified"], "canvas": None,
                                 "layers": [{"id": i, "name": i, "opacity": 1, "adjustment": None if n else {"kind": "Tonal Contrast",
                                             "filterLayerSettings": {"tonal": {"amount": 40, "radius": 30}}}}
                                            for n, i in enumerate(case["layers"])]})
            elif tool == "preview":
                answer = {"content": [{"type": "image", "mimeType": "image/png", "data": "A" * 3_000_000}]}
            elif tool == "save_project":
                if case.get("writes", True):
                    path = case["manifest"]; data = open(path).read()
                    time.sleep(0.02); open(path + ".new", "w").write(data); os.replace(path + ".new", path)
                answer = result({"id": "T1", "title": "Anna", "modified": False, "layers": []})
        print(json.dumps({"jsonrpc": "2.0", "id": message["id"], "result": answer}), flush=True)
    """#

    @MainActor static func main() async {
        let fm = FileManager.default
        let work = fm.temporaryDirectory.appendingPathComponent("save-tests-\(UUID().uuidString)")
        let app = work.appendingPathComponent("Compositor.app")
        let macOS = app.appendingPathComponent("Contents/MacOS")
        let server = macOS.appendingPathComponent("compositor-mcp")
        let project = work.appendingPathComponent("Anna.comp")
        let manifest = project.appendingPathComponent("manifest.json")
        let calls = macOS.appendingPathComponent("calls.txt")
        defer { try? fm.removeItem(at: work) }
        try! fm.createDirectory(at: macOS, withIntermediateDirectories: true)
        try! fm.createDirectory(at: project.appendingPathComponent("images"), withIntermediateDirectories: true)

        print("== finding the server")
        expect(CompositorMCP.server(in: app), nil, "a Compositor before 1.8 has no server")
        expect(CompositorMCP.server(in: nil), nil, "no Compositor, no server")
        try! standIn.write(to: server, atomically: true, encoding: .utf8)
        expect(CompositorMCP.server(in: app), nil, "a file that can't be run isn't one")
        try! fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: server.path)
        expect(CompositorMCP.server(in: app)?.path, server.path, "1.8's is inside the app")

        let a = "AAAAAAAA-0000-0000-0000-000000000001", b = "AAAAAAAA-0000-0000-0000-000000000002"
        /// One save: Compositor as `state` says, the project on disk in `version` with `layers`. The answer and the calls.
        func save(_ state: [String: Any], version: Int = 23, layers: [String] = [a, b],
                  cancelAfter: Double? = nil) async -> (CompositorMCP.Answer, [String], Double) {
            try? fm.removeItem(at: calls)
            let disk: [String: Any] = ["version": version, "layers": layers.map { ["id": $0] }]
            try! JSONSerialization.data(withJSONObject: disk).write(to: manifest)
            var state: [String: Any] = ["modified": true, "layers": [a, b], "manifest": manifest.path].merging(state) { $1 }
            state["layers"] = (state["layers"] as! [String]).map { $0.lowercased() }
            try! JSONSerialization.data(withJSONObject: state).write(to: macOS.appendingPathComponent("case.json"))
            let mcp = CompositorMCP(server: server, app: app, lookTimeout: 5, saveTimeout: 5, retryDelay: .milliseconds(20))
            if let cancelAfter { Task { try? await Task.sleep(for: .seconds(cancelAfter)); mcp.cancel() } }
            let started = Date()
            let answer = await mcp.save(project)
            let seconds = Date().timeIntervalSince(started)
            let lines = ((try? String(contentsOf: calls, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
            return (answer, lines.filter { !$0.hasPrefix("hello") }, seconds)
        }
        let looked = ["list_projects", "get_project T1"]
        let saved = looked + ["save_project T1"]

        print("== saving when needed")
        var (answer, asked, seconds) = await save([:])
        expect(answer, .outcome(.saved), "unsaved changes are saved")
        expect(asked, saved, "...after a look at which project is in front, and at its layers")
        expect((try? String(contentsOf: calls, encoding: .utf8))?.contains("hello retouch-studio") ?? false, true, "it introduces itself")
        (answer, asked, seconds) = await save(["modified": false])
        expect(answer, .outcome(.unchanged), "nothing to save: nothing is saved")
        expect(asked, looked + ["preview T1"], "...once a preview shows no edit is under way")
        expect(seconds < 4, true, "...the preview's 3 MB line read quickly (\(String(format: "%.1f", seconds)) s)")
        (answer, asked, _) = await save(["modified": false], version: 18)
        expect(answer, .outcome(.saved), "an older format is saved all the same, for the live layers")
        expect(asked, saved, "...with no preview")
        (answer, asked, _) = await save(["modified": false], version: 19)
        expect(answer, .outcome(.unchanged), "format 19 has the live layers already")
        (answer, asked, _) = await save(["modified": false], version: 12, layers: [a, b, "AAAAAAAA-0000-0000-0000-000000000003"])
        expect(answer, .outcome(.unchanged), "not when Compositor has yet to load the layers just written")
        expect(asked.contains { $0.hasPrefix("save") }, false, "...as it would write over them")

        print("== another project in front")
        (answer, asked, _) = await save(["title": "Bea"])
        expect(answer, .outcome(.otherProject), "another name")
        expect(asked, ["list_projects"], "...and nothing more is asked")
        (answer, _, _) = await save(["active": false])
        expect(answer, .outcome(.otherProject), "this one in another tab (which isn't switched to)")
        (answer, asked, _) = await save(["layers": ["AAAAAAAA-0000-0000-0000-000000000009"]])
        expect(answer, .outcome(.otherProject), "the same name, other layers")
        expect(asked, looked, "...isn't saved")
        (answer, _, _) = await save(["writes": false])
        expect(answer, .outcome(.sameName), "a copy elsewhere (same name, same layers): this file didn't change")
        (answer, _, _) = await save(["save_project": "That project isn't the active tab. Call select_project before editing."])
        expect(answer, .outcome(.otherProject), "switched to another tab just before the save")

        print("== MCP off, or its server no use: File › Save instead")
        (answer, asked, _) = await save(["list_projects": "MCP control is off. Enable Allow MCP control in Compositor → Settings → General."])
        expect(answer, .unavailable, "MCP control is off")
        expect(asked, ["list_projects"], "...and nothing more is asked")
        (answer, _, _) = await save(["list_projects": "die"])
        expect(answer, .unavailable, "the server ends without an answer while only looking")
        (answer, _, _) = await save(["list_projects": "garbage"])
        expect(answer, .unavailable, "...or prints something else")
        let missing = await CompositorMCP(server: work.appendingPathComponent("none"), app: nil).save(project)
        expect(missing, .unavailable, "the server can't be started")
        let nowhere = await CompositorMCP(server: server, app: nil).save(work.appendingPathComponent("None.comp"))
        expect(nowhere, .unavailable, "the project can't be read")

        print("== an edit under way")
        let busy = "Finish the current editor operation and make sure a project is open."
        (answer, _, _) = await save(["save_project": busy])
        expect(answer, .unfinished, "a save refused: ⌘S may still finish the edit and save")
        (answer, asked, _) = await save(["modified": false, "preview": busy, "save_project": busy])
        expect(answer, .unfinished, "...one that doesn't count as a change yet is found by the preview")
        expect(asked, looked + ["preview T1", "save_project T1"], "...and then the save is asked for")

        print("== no clear answer to a save: the retouch stops")
        (answer, asked, seconds) = await save(["save_project": "hang"])
        expect(answer, .outcome(.unanswered), "a save that times out")
        expect(asked, saved, "...isn't asked for twice")
        (answer, asked, _) = await save(["save_project": "die"])
        expect(answer, .outcome(.unanswered), "the server ends during the save")
        expect(asked, saved, "...which isn't asked for twice either")
        (answer, _, seconds) = await save(["save_project": "stuck"])
        expect(answer, .outcome(.unanswered), "a server past its own timeout is stopped")
        expect(seconds < 14, true, "...soon after it (\(String(format: "%.1f", seconds)) s)")
        (answer, _, _) = await save(["save_project": "The project wasn’t saved."])
        expect(answer, .outcome(.notSaved("它说：The project wasn't saved.")), "Compositor couldn't write it: its reason is passed on")

        print("== no answer while only looking: File › Save instead")
        (answer, asked, _) = await save(["list_projects": "hang"])
        expect(answer, .silent, "Compositor doesn't answer at all (its Allow question left open, say)")
        expect(asked, ["list_projects"], "...and nothing more is asked")
        (answer, _, _) = await save(["get_project": "hang"])
        expect(answer, .silent, "...or not about the project")
        (answer, asked, _) = await save(["modified": false, "preview": "hang"])
        expect(answer, .silent, "...or not to the preview")
        expect(asked.contains { $0.hasPrefix("save") }, false, "...and no save has been asked for")

        print("== Compositor at another MCP request")
        let handling = "Compositor is handling another request. Try again when it finishes."
        (answer, asked, _) = await save(["save_project": [handling, handling, 0]])
        expect(answer, .outcome(.saved), "asked again until it's free")
        expect(asked, saved + ["save_project T1", "save_project T1"], "...each of them answered before the next")
        (answer, asked, _) = await save(["list_projects": handling])
        expect({ if case .outcome(.notSaved(let reason)) = answer { return reason.contains("另一个 MCP 请求") } else { return false } }(), true,
               "still not free: the retouch stops and says why")
        expect(asked.count, 4, "...after four tries")

        print("== the stop button")
        (answer, _, seconds) = await save(["save_project": "stuck"], cancelAfter: 1)
        expect(answer, .outcome(.unanswered), "stops the wait")
        expect(seconds < 3, true, "...at once (\(String(format: "%.1f", seconds)) s)")
        (answer, _, seconds) = await save(["list_projects": "stuck"], cancelAfter: 1)
        expect(answer, .silent, "...while only looking too (the link then saves nothing, as it was cancelled)")
        expect(seconds < 3, true, "...at once (\(String(format: "%.1f", seconds)) s)")

        print("== a command's input and output")
        var lines: [String] = []
        let status = await CommandRun(URL(fileURLWithPath: "/bin/cat"), [], input: Data("一\n\ntwo\nlast".utf8)).run { lines.append($0) }
        expect(lines, ["一", "", "two", "last"], "lines come back whole: an empty one, and a last one without its newline")
        expect(status, 0, "...and the command ends when its input does")
        let gone = await CommandRun(URL(fileURLWithPath: "/usr/bin/false"), [], input: Data(count: 60_000)).run { _ in }
        expect(gone, 1, "a command gone before it reads its input doesn't end the app")

        print("== the window it needs on screen")
        func window(_ pid: Int32, layer: Int = 0, _ width: Double = 1400, _ height: Double = 900) -> [String: Any] {
            [kCGWindowOwnerPID as String: NSNumber(value: pid), kCGWindowLayer as String: NSNumber(value: layer),
             kCGWindowBounds as String: ["X": 0, "Y": 0, "Width": width, "Height": height]]
        }
        expect(CompositorLink.showsWindow(of: 7, among: [window(3), window(7)]), true, "an editor window on screen")
        expect(CompositorLink.showsWindow(of: 7, among: [window(3)]), false, "only other apps' (closed, minimized or hidden)")
        expect(CompositorLink.showsWindow(of: 7, among: [window(7, layer: 3), window(7, 260, 600)]), false, "only a floating panel, or a narrow one")
        expect(CompositorLink.showsWindow(of: 7, among: []), false, "none listed")

        print("== what the queue does with it")
        let stopping: [CompositorLink.SaveOutcome] = [.unanswered, .notSaved("忙")]
        let going: [CompositorLink.SaveOutcome] = [.saved, .unchanged, .nothingToSave, .otherProject, .sameName, .noMenu, .unreadable, .noAccess]
        expect(stopping.allSatisfy { $0.stop != nil } && going.allSatisfy { $0.stop == nil }, true, "only an unclear or failed save stops it")
        expect((stopping + going).allSatisfy { Studio.saveNote($0).hasPrefix("[app] ") && Studio.saveNote($0).count > 10 }, true,
               "every outcome has its line in the log")
        Script.override = work.appendingPathComponent("script.py")
        try! Data().write(to: Script.override!)
        // A stand-in for Python, so it shows whether the script was started.
        let support = work.appendingPathComponent("support")
        let python = support.appendingPathComponent("venv/bin/python3")
        try! fm.createDirectory(at: python.deletingLastPathComponent(), withIntermediateDirectories: true)
        try! "#!/bin/sh\necho '[OK] started'\n".write(to: python, atomically: true, encoding: .utf8)
        try! fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: python.path)
        for (outcome, runs) in [(CompositorLink.SaveOutcome.unanswered, false), (.notSaved("忙"), false), (.unchanged, true), (.saved, true)] {
            let environment = PythonEnvironment(support: support)
            environment.state = .ready
            let studio = Studio(environment: environment, compositor: CompositorLink(front: .project(project), recent: [], save: outcome))
            studio.jobs = [RetouchJob(source: project)]
            await studio.start()
            let job = studio.jobs[0]
            expect(job.log.contains("started"), runs, "\(outcome): the script is \(runs ? "run" : "not run")")
            expect(job.status, runs ? .done : .failed(outcome.stop ?? ""), "...and the job says so")
            expect(job.finished != nil && job.fraction == nil && !studio.isRunning, true, "...and has ended")
        }

        print(failures == 0 ? "all save tests passed" : "\(failures) FAILED")
        exit(failures == 0 ? 0 : 1)
    }
}
