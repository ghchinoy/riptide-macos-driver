// Copyright 2026 Google LLC
// Licensed under the Apache License, Version 2.0

import CoreGraphics
import Foundation
import Testing
@testable import RiptideMacOSDriverCore

private final class MockBackend: DriverBackend, @unchecked Sendable {
    var permissions = PermissionsReport(accessibility: true, postEvent: true, screenRecording: true, guidance: [])
    var windows: [WindowInfo] = [
        WindowInfo(
            windowID: 101,
            pid: 5001,
            app: "Elvish",
            bundleID: "com.ghchinoy.elvish",
            title: "Elvish Studio",
            x: 100,
            y: 50,
            width: 1200,
            height: 800,
            isFrontmost: false
        ),
        WindowInfo(
            windowID: 202,
            pid: 5002,
            app: "Calculator",
            bundleID: "com.apple.calculator",
            title: "Calculator",
            x: 300,
            y: 200,
            width: 400,
            height: 500,
            isFrontmost: true
        ),
    ]

    var lastActSelector: WindowSelector?
    var lastAction: String?
    var lastArgs: [String: JSONValue]?
    var recordingOutputPath: String?
    var recordingFPS: Int?

    var axProbeResult = AXProbeResult(nodes: [
        AXNode(role: "AXButton", title: "Run", frame: AXFrame(x: 20, y: 30, width: 80, height: 32)),
    ])

    func checkPermissions(prompt: Bool) -> PermissionsReport {
        permissions
    }

    func probeAXTree(window: WindowInfo, maxDepth: Int, maxNodes: Int) -> AXProbeResult {
        axProbeResult
    }

    func resolveWindow(selector: WindowSelector) async throws -> WindowInfo {
        try WindowManager.selectWindow(from: windows, selector: selector)
    }

    func startRecording(window: WindowInfo, outputPath: String, fps: Int) async throws -> RecordingResult {
        recordingOutputPath = outputPath
        recordingFPS = fps
        return RecordingResult(
            ok: true,
            outputPath: outputPath,
            windowID: window.windowID,
            app: window.app,
            width: Int(window.width.rounded()),
            height: Int(window.height.rounded()),
            frames: 0,
            dropped: 0
        )
    }

    func stopRecording() async throws -> RecordingResult {
        RecordingResult(
            ok: true,
            outputPath: recordingOutputPath ?? "",
            windowID: 101,
            app: "Elvish",
            width: 1200,
            height: 800,
            frames: 24,
            dropped: 0
        )
    }

    func listWindows() -> [WindowInfo] {
        windows
    }

    func observeWindow(selector: WindowSelector, includeAXT: Bool) async throws -> ObservationResult {
        let win = try WindowManager.selectWindow(from: windows, selector: selector)
        let ax: [AXNode]? = includeAXT ? [
            AXNode(role: "AXButton", title: "Run", frame: AXFrame(x: 20, y: 30, width: 80, height: 32)),
        ] : nil
        return ObservationResult(window: win, pngData: Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A]), axTree: ax)
    }

    func actWindow(selector: WindowSelector, action: String, args: [String: JSONValue]) async throws -> (window: WindowInfo, message: String) {
        let win = try WindowManager.selectWindow(from: windows, selector: selector)
        lastActSelector = selector
        lastAction = action
        lastArgs = args
        return (win, "executed \(action)")
    }
}

@Suite("WindowManager & Coordinate Conversion")
struct WindowManagerTests {
    let sampleWindows: [WindowInfo] = [
        WindowInfo(windowID: 1, pid: 10, app: "Elvish", bundleID: "com.ghchinoy.elvish", title: "Toolbar", x: 10, y: 10, width: 200, height: 100, isFrontmost: false),
        WindowInfo(windowID: 2, pid: 10, app: "Elvish", bundleID: "com.ghchinoy.elvish", title: "Main Workspace", x: 100, y: 80, width: 1200, height: 800, isFrontmost: false),
        WindowInfo(windowID: 3, pid: 20, app: "Notes", bundleID: "com.apple.Notes", title: "Daily", x: 400, y: 120, width: 600, height: 500, isFrontmost: true),
    ]

    @Test("Selects largest window by exact bundle ID")
    func selectsByBundleID() throws {
        let win = try WindowManager.selectWindow(from: sampleWindows, selector: WindowSelector(app: "com.ghchinoy.elvish"))
        #expect(win.windowID == 2)
    }

    @Test("Does not let IDE window title hijack app selector when allowTitleMatch is false")
    func skipsTitleMatchWhenLaunchingApp() {
        let windowsWithZed = [
            WindowInfo(windowID: 99, pid: 99, app: "Zed", bundleID: "dev.zed.Zed", title: "elvish-app — main.swift", x: 0, y: 0, width: 1200, height: 800, isFrontmost: true),
        ]
        #expect(throws: WindowManagerError.self) {
            _ = try WindowManager.selectWindow(from: windowsWithZed, selector: WindowSelector(app: "Elvish"), allowTitleMatch: false)
        }
        let fallback = try? WindowManager.selectWindow(from: windowsWithZed, selector: WindowSelector(app: "Elvish"), allowTitleMatch: true)
        #expect(fallback?.windowID == 99)
    }

    @Test("Falls back to frontmost window when selector is empty")
    func selectsFrontmost() throws {
        let win = try WindowManager.selectWindow(from: sampleWindows, selector: WindowSelector())
        #expect(win.windowID == 3)
    }

    @Test("Converts window-local coordinates to global screen point with clamping")
    func convertsCoordinates() {
        let win = sampleWindows[1] // origin (100, 80), size 1200x800
        let pt = win.toScreenPoint(localX: 250, localY: 120)
        #expect(pt.x == 350)
        #expect(pt.y == 200)

        let clamped = win.toScreenPoint(localX: -50, localY: 9999)
        #expect(clamped.x == 100)
        #expect(clamped.y == 879)
    }
}

@Suite("KeyMap Parsing")
struct KeyMapTests {
    @Test("Parses Command+Shift+S chord")
    func parsesHotkeyChord() throws {
        let chord = try KeyMap.parseChord(keys: ["command", "shift", "s"])
        #expect(chord.keyCode == 1)
        #expect(chord.modifiers.contains(.maskCommand))
        #expect(chord.modifiers.contains(.maskShift))
    }

    @Test("Parses Enter and Arrow keys")
    func parsesNamedKeys() throws {
        #expect(KeyMap.keyCode(for: "Enter") == 36)
        #expect(KeyMap.keyCode(for: "Escape") == 53)
        #expect(KeyMap.keyCode(for: "ArrowDown") == 125)
    }

    @Test("Rejects unknown key names")
    func rejectsUnknownKey() {
        #expect(throws: InputError.self) {
            _ = try KeyMap.parseChord(keys: ["cmd", "not_a_real_key"])
        }
    }
}

@Suite("MCP JSON-RPC Protocol & RiptideMacOS Profile")
struct MCPServerTests {
    @Test("Handles initialize, notifications/initialized, tools/list, observe_window, and act_window with capture_id pinning")
    func fullMCPLifecycle() async throws {
        let backend = MockBackend()
        let server = MCPServer(backend: backend)

        // 1. Initialize
        let initReply = await server.handleLine(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26","capabilities":{},"clientInfo":{"name":"test","version":"1.0"}}}"#)
        let initJSON = try decode(initReply)
        #expect(initJSON["result"]?.objectValue?["serverInfo"]?.objectValue?["name"]?.stringValue == "riptide-macos-driver")

        // 2. Notification produces nil reply
        let notifReply = await server.handleLine(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#)
        #expect(notifReply == nil)

        // 3. tools/list returns 7 tools
        let listReply = await server.handleLine(#"{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{}}"#)
        let listJSON = try decode(listReply)
        let tools = listJSON["result"]?.objectValue?["tools"]?.arrayValue ?? []
        let names = Set(tools.compactMap { $0.objectValue?["name"]?.stringValue })
        #expect(names == Set(["doctor", "permissions_status", "list_windows", "observe_window", "act_window", "start_recording", "stop_recording"]))

        // 5b. start_recording and stop_recording dispatch cleanly
        let recStartReply = await server.handleLine(#"{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"start_recording","arguments":{"app":"com.ghchinoy.elvish","output_path":"/tmp/session.mp4","fps":12}}}"#)
        let recStartJSON = try decode(recStartReply)
        #expect(recStartJSON["result"]?.objectValue?["isError"]?.boolValue == false)
        #expect(backend.recordingOutputPath == "/tmp/session.mp4")
        #expect(backend.recordingFPS == 12)

        let recStopReply = await server.handleLine(#"{"jsonrpc":"2.0","id":6,"method":"tools/call","params":{"name":"stop_recording","arguments":{}}}"#)
        let recStopJSON = try decode(recStopReply)
        let recStopText = recStopJSON["result"]?.objectValue?["content"]?.arrayValue?.first?.objectValue?["text"]?.stringValue ?? ""
        let recStopMeta = try decode(recStopText)
        #expect(recStopMeta["frames"]?.intValue == 24)

        // 3b. doctor tool returns structured checks
        let docReply = await server.handleLine(#"{"jsonrpc":"2.0","id":20,"method":"tools/call","params":{"name":"doctor","arguments":{}}}"#)
        let docJSON = try decode(docReply)
        #expect(docJSON["result"]?.objectValue?["isError"]?.boolValue == false)
        let docText = docJSON["result"]?.objectValue?["content"]?.arrayValue?.first?.objectValue?["text"]?.stringValue ?? ""
        let docMeta = try decode(docText)
        #expect(docMeta["ready"]?.boolValue == true)
        #expect((docMeta["checks"]?.arrayValue?.count ?? 0) >= 4)

        // 4. observe_window returns JSON metadata + base64 PNG ImageContent
        let obsReply = await server.handleLine(#"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"observe_window","arguments":{"app":"com.ghchinoy.elvish","include_axt":true}}}"#)
        let obsJSON = try decode(obsReply)
        let obsContent = obsJSON["result"]?.objectValue?["content"]?.arrayValue ?? []
        #expect(obsContent.count == 2)
        #expect(obsContent[1].objectValue?["type"]?.stringValue == "image")
        #expect(obsContent[1].objectValue?["mimeType"]?.stringValue == "image/png")

        let metaStr = obsContent[0].objectValue?["text"]?.stringValue ?? ""
        let meta = try decode(metaStr)
        let captureID = meta["capture_id"]?.stringValue ?? ""
        #expect(captureID == "mac-cap-1")
        #expect(meta["width"]?.intValue == 1200)
        #expect(meta["ax_tree"]?.arrayValue?.count == 1)

        // 5. act_window pins to window_id 101 via capture_id even without app arg
        let actReq = #"{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"act_window","arguments":{"action":"click","capture_id":"mac-cap-1","args":{"x":600,"y":400}}}}"#
        let actReply = await server.handleLine(actReq)
        let actJSON = try decode(actReply)
        #expect(actJSON["result"]?.objectValue?["isError"]?.boolValue == false)
        #expect(backend.lastActSelector?.windowID == 101)
        #expect(backend.lastAction == "click")
        #expect(backend.lastArgs?["x"]?.intValue == 600)
    }

    private func decode(_ raw: String?) throws -> [String: JSONValue] {
        let str = try #require(raw)
        let val = try JSONDecoder().decode(JSONValue.self, from: Data(str.utf8))
        return try #require(val.objectValue)
    }
}

@Suite("DriverDoctor & Code Signature Diagnostics")
struct DoctorTests {
    @Test("Parses ad-hoc and Developer ID codesign output")
    func parsesCodesignOutput() {
        let adhoc = """
        Executable=/tmp/riptide-macos-driver
        Identifier=com.ghchinoy.riptide-macos-driver
        Signature=adhoc
        """
        let adhocInfo = DriverDoctor.parseCodesignOutput(adhoc, exitCode: 0)
        #expect(adhocInfo.signed == true)
        #expect(adhocInfo.adHoc == true)
        #expect(adhocInfo.identifier == "com.ghchinoy.riptide-macos-driver")

        let devID = """
        Executable=/tmp/riptide-macos-driver
        Identifier=com.ghchinoy.riptide-macos-driver
        Authority=Developer ID Application: Example Corp (TEAM123)
        """
        let devInfo = DriverDoctor.parseCodesignOutput(devID, exitCode: 0)
        #expect(devInfo.signed == true)
        #expect(devInfo.adHoc == false)
        #expect(devInfo.authority.contains("Developer ID Application"))

        let unsigned = DriverDoctor.parseCodesignOutput("code object is not signed at all", exitCode: 1)
        #expect(unsigned.signed == false)
    }

    @Test("Formats human-readable doctor output with missing Post Event remediation")
    func formatsDoctorReport() {
        let app = ResponsibleAppInfo(name: "Rex", bundleID: "com.superlogical.rex", bundlePath: "/Applications/Rex.app", pid: 123)
        let perms = PermissionsReport(accessibility: true, postEvent: false, screenRecording: true, responsibleApp: app, guidance: [])
        let sig = CodeSignatureInfo(signed: true, adHoc: true, identifier: "com.ghchinoy.riptide-macos-driver", authority: "", summary: "ad-hoc (com.ghchinoy.riptide-macos-driver)")
        let report = DoctorReport(
            ready: false,
            executablePath: "/tmp/riptide-macos-driver",
            responsibleApp: app,
            codeSignature: sig,
            permissions: perms,
            visibleWindowCount: 5,
            checks: [
                DoctorCheck(id: "post_event", name: "CGEvent Post Event", status: .fail, detail: "MISSING", remediation: "Reopen Rex"),
            ]
        )
        let text = report.formatHuman()
        #expect(text.contains("/Applications/Rex.app"))
        #expect(text.contains("NOT READY"))
        #expect(text.contains("Reopen Rex"))
    }

    @Test("Resolves enclosing .app bundle for daemon and GUI terminal paths")
    func resolvesEnclosingAppBundle() {
        let rexServer = PermissionsChecker.enclosingAppBundle(
            forExecutablePath: "/Users/example/Library/Application Support/com.superlogical.rex/RexServer/Versions/Current/Rex Server.app/Contents/MacOS/rex",
            pid: 2617
        )
        #expect(rexServer?.name == "Rex Server")
        #expect(rexServer?.bundlePath.hasSuffix("Rex Server.app") == true)
        #expect(rexServer?.pid == 2617)

        let terminal = PermissionsChecker.enclosingAppBundle(
            forExecutablePath: "/System/Applications/Utilities/Terminal.app/Contents/MacOS/Terminal",
            pid: 42
        )
        #expect(terminal?.bundlePath == "/System/Applications/Utilities/Terminal.app")

        let shell = PermissionsChecker.enclosingAppBundle(forExecutablePath: "/bin/zsh", pid: 99)
        #expect(shell == nil)
    }

    @Test("Fails doctor readiness when live AX probe returns AXError.apiDisabled")
    func failsOnAXAPIDisabled() {
        let backend = MockBackend()
        backend.permissions = PermissionsReport(
            accessibility: true,
            postEvent: true,
            screenRecording: true,
            responsibleApp: ResponsibleAppInfo(
                name: "Rex Server",
                bundleID: "com.superlogical.rex.server",
                bundlePath: "/Users/example/Library/Application Support/com.superlogical.rex/RexServer/Versions/Current/Rex Server.app",
                pid: 2617
            ),
            guidance: []
        )
        backend.axProbeResult = AXProbeResult(nodes: [], axErrorCode: -25211, apiDisabled: true)

        let report = DriverDoctor.run(backend: backend)
        #expect(report.ready == false)
        let probeCheck = report.checks.first(where: { $0.id == "ax_probe" })
        #expect(probeCheck?.status == .fail)
        #expect(probeCheck?.detail.contains("-25211") == true)
        #expect(probeCheck?.remediation?.contains("Rex Server.app") == true)
    }
}

@Suite("AgentIPC Unix Socket Server & Client")
struct AgentIPCTests {
    @Test("Rejects overly long Unix domain socket paths exceeding sun_path")
    func rejectsOverlongSocketPath() {
        let tooLong = "/tmp/" + String(repeating: "a", count: 140) + ".sock"
        #expect(throws: AgentIPCError.self) {
            _ = try AgentIPC.makeSockAddr(path: tooLong)
        }
    }

    @Test("Serves doctor and observe_window MCP JSON-RPC calls over Unix socket")
    func unixSocketRoundTrip() async throws {
        let sockDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("rmd-test-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: sockDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: sockDir) }

        let sockPath = sockDir.appendingPathComponent("agent.sock").path
        let backend = MockBackend()
        let server = AgentSocketServer(socketPath: sockPath, backend: backend)
        try server.startListening()

        let acceptTask = Task {
            await server.acceptLoop()
        }
        defer {
            server.stop()
            acceptTask.cancel()
        }

        #expect(AgentIPC.canConnect(socketPath: sockPath) == true)

        let docRPC = try AgentIPC.callSingleTool(socketPath: sockPath, toolName: "doctor")
        let docText = docRPC["result"]?
            .objectValue?["content"]?
            .arrayValue?
            .first?
            .objectValue?["text"]?
            .stringValue ?? ""
        let docData = try JSONDecoder().decode(DoctorReport.self, from: Data(docText.utf8))
        #expect(docData.ready == true)

        let obsRPC = try AgentIPC.callSingleTool(
            socketPath: sockPath,
            toolName: "observe_window",
            arguments: ["app": .string("com.ghchinoy.elvish"), "include_axt": .bool(true)]
        )
        let obsContent = obsRPC["result"]?.objectValue?["content"]?.arrayValue ?? []
        #expect(obsContent.count == 2)
        #expect(obsContent[1].objectValue?["type"]?.stringValue == "image")
    }

    @Test("Resolves currentExecutablePath to a real non-empty path without CWD corruption")
    func resolvesCurrentExecutablePath() {
        let exe = PermissionsChecker.currentExecutablePath()
        #expect(!exe.isEmpty)
        #expect(FileManager.default.fileExists(atPath: exe))
    }
}
