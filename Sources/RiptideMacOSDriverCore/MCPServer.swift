// Copyright 2026 Google LLC
// Licensed under the Apache License, Version 2.0

import Foundation

public struct ObservationResult: Sendable {
    public let window: WindowInfo
    public let pngData: Data
    public let axTree: [AXNode]?

    public init(window: WindowInfo, pngData: Data, axTree: [AXNode]?) {
        self.window = window
        self.pngData = pngData
        self.axTree = axTree
    }
}

/// Abstracts native macOS APIs so the MCP JSON-RPC server can be tested
/// deterministically without requiring live TCC permissions.
public protocol DriverBackend: Sendable {
    func checkPermissions(prompt: Bool) -> PermissionsReport
    func listWindows() -> [WindowInfo]
    func observeWindow(selector: WindowSelector, includeAXT: Bool) async throws -> ObservationResult
    func actWindow(selector: WindowSelector, action: String, args: [String: JSONValue]) async throws -> (window: WindowInfo, message: String)
    func probeAXTree(window: WindowInfo, maxDepth: Int, maxNodes: Int) -> AXProbeResult
    func resolveWindow(selector: WindowSelector) async throws -> WindowInfo
    func startRecording(window: WindowInfo, outputPath: String, fps: Int) async throws -> RecordingResult
    func stopRecording() async throws -> RecordingResult
}

public extension DriverBackend {
    func probeAXTree(window: WindowInfo, maxDepth: Int, maxNodes: Int) -> AXProbeResult {
        AXTreeExtractor.probe(for: window, maxDepth: maxDepth, maxNodes: maxNodes)
    }

    func resolveWindow(selector: WindowSelector) async throws -> WindowInfo {
        try WindowManager.selectWindow(from: listWindows(), selector: selector)
    }

    func startRecording(window: WindowInfo, outputPath: String, fps: Int) async throws -> RecordingResult {
        RecordingResult(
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
            outputPath: "",
            windowID: 0,
            app: "",
            width: 0,
            height: 0,
            frames: 0,
            dropped: 0
        )
    }
}

public final class LiveMacOSBackend: DriverBackend, @unchecked Sendable {
    private let recorderLock = NSLock()
    private var activeRecorder: WindowVideoRecorder?

    public init() {}

    public func checkPermissions(prompt: Bool) -> PermissionsReport {
        PermissionsChecker.check(prompt: prompt)
    }

    public func listWindows() -> [WindowInfo] {
        WindowManager.listWindows()
    }

    public func resolveWindow(selector: WindowSelector) async throws -> WindowInfo {
        let windows = WindowManager.listWindows()
        do {
            // Avoid matching unrelated IDE window titles (e.g. "elvish" in Zed) before trying to launch the real app.
            return try WindowManager.selectWindow(
                from: windows,
                selector: selector,
                allowTitleMatch: selector.app == nil
            )
        } catch WindowManagerError.windowNotFound where selector.app != nil {
            do {
                return try await WindowManager.launchAndWaitForWindow(appQuery: selector.app!)
            } catch {
                return try WindowManager.selectWindow(from: WindowManager.listWindows(), selector: selector, allowTitleMatch: true)
            }
        }
    }

    public func observeWindow(selector: WindowSelector, includeAXT: Bool) async throws -> ObservationResult {
        let window = try await resolveWindow(selector: selector)
        let png = try await ScreenCapture.captureWindowPNG(window: window)
        let ax = includeAXT ? AXTreeExtractor.extract(for: window) : nil
        return ObservationResult(window: window, pngData: png, axTree: ax)
    }

    public func actWindow(
        selector: WindowSelector,
        action: String,
        args: [String: JSONValue]
    ) async throws -> (window: WindowInfo, message: String) {
        let window = try await resolveWindow(selector: selector)
        let msg = try await InputController.execute(action: action, args: args, window: window)
        return (window, msg)
    }

    public func startRecording(window: WindowInfo, outputPath: String, fps: Int) async throws -> RecordingResult {
        if let existing = takeRecorder() {
            _ = try? await existing.stop()
        }
        let recorder = try WindowVideoRecorder(window: window, outputPath: outputPath, fps: fps)
        try await recorder.start()
        setRecorder(recorder)
        return RecordingResult(
            ok: true,
            outputPath: recorder.outputURL.path,
            windowID: window.windowID,
            app: window.app,
            width: recorder.width,
            height: recorder.height,
            frames: 0,
            dropped: 0
        )
    }

    public func stopRecording() async throws -> RecordingResult {
        guard let recorder = takeRecorder() else {
            return RecordingResult(ok: true, outputPath: "", windowID: 0, app: "", width: 0, height: 0, frames: 0, dropped: 0)
        }
        return try await recorder.stop()
    }

    private func setRecorder(_ recorder: WindowVideoRecorder) {
        recorderLock.lock()
        activeRecorder = recorder
        recorderLock.unlock()
    }

    private func takeRecorder() -> WindowVideoRecorder? {
        recorderLock.lock()
        let current = activeRecorder
        activeRecorder = nil
        recorderLock.unlock()
        return current
    }
}

/// Spec-compliant newline-delimited JSON-RPC 2.0 MCP server over stdio.
/// Interoperates with Riptide's `MCPDriver` (`--driver macos`, `ProfileRiptideMacOS`)
/// and standalone MCP hosts such as Antigravity, Claude Code, Gemini CLI, and Cursor.
public actor MCPServer {
    public static let serverName = "riptide-macos-driver"
    public static let serverVersion = "0.3.0"
    public static let defaultProtocolVersion = "2025-03-26"

    private let backend: any DriverBackend
    private var captureSeq: Int = 0
    private var captureWindows: [String: WindowInfo] = [:]

    public init(backend: any DriverBackend = LiveMacOSBackend()) {
        self.backend = backend
    }

    /// Processes a single JSON-RPC 2.0 request line. Returns `nil` for notifications.
    public func handleLine(_ line: String) async -> String? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        guard let data = trimmed.data(using: .utf8),
              let req = try? JSONDecoder().decode(JSONValue.self, from: data),
              let obj = req.objectValue else {
            return encodeJSON(errorResponse(id: .null, code: -32700, message: "Parse error"))
        }

        let id = obj["id"]
        guard let method = obj["method"]?.stringValue else {
            if let id {
                return encodeJSON(errorResponse(id: id, code: -32600, message: "Invalid Request: missing method"))
            }
            return nil
        }

        // JSON-RPC notifications omit "id" and receive no response.
        guard let id else {
            return nil
        }

        let params = obj["params"]?.objectValue ?? [:]

        switch method {
        case "initialize":
            let clientProto = params["protocolVersion"]?.stringValue ?? Self.defaultProtocolVersion
            let result: JSONValue = .object([
                "protocolVersion": .string(clientProto),
                "capabilities": .object([
                    "tools": .object(["listChanged": .bool(false)]),
                ]),
                "serverInfo": .object([
                    "name": .string(Self.serverName),
                    "version": .string(Self.serverVersion),
                ]),
            ])
            return encodeJSON(successResponse(id: id, result: result))

        case "ping":
            return encodeJSON(successResponse(id: id, result: .object([:])))

        case "tools/list":
            let result: JSONValue = .object([
                "tools": .array(Self.toolDefinitions),
            ])
            return encodeJSON(successResponse(id: id, result: result))

        case "tools/call":
            guard let toolName = params["name"]?.stringValue else {
                return encodeJSON(errorResponse(id: id, code: -32602, message: "Missing tool name"))
            }
            let args = params["arguments"]?.objectValue ?? [:]
            let toolResult = await dispatchTool(name: toolName, args: args)
            return encodeJSON(successResponse(id: id, result: toolResult))

        default:
            return encodeJSON(errorResponse(id: id, code: -32601, message: "Method not found: \(method)"))
        }
    }

    /// Runs the stdio read/write loop until stdin closes (EOF).
    public func runStdio() async {
        while let line = Swift.readLine(strippingNewline: true) {
            if let reply = await handleLine(line) {
                FileHandle.standardOutput.write(Data((reply + "\n").utf8))
            }
        }
        _ = try? await backend.stopRecording()
    }

    private func dispatchTool(name: String, args: [String: JSONValue]) async -> JSONValue {
        do {
            switch name {
            case "doctor":
                let report = DriverDoctor.run(backend: backend)
                return textToolResult(encodeCodable(report), isError: false)

            case "permissions_status":
                let prompt = args["prompt"]?.boolValue ?? false
                let report = backend.checkPermissions(prompt: prompt)
                return textToolResult(encodeCodable(report), isError: false)

            case "list_windows":
                let windows = backend.listWindows()
                let payload = WindowsListPayload(count: windows.count, windows: windows)
                return textToolResult(encodeCodable(payload), isError: false)

            case "observe_window":
                let selector = parseSelector(args: args)
                let includeAXT = args["include_axt"]?.boolValue ?? false
                let obs = try await backend.observeWindow(selector: selector, includeAXT: includeAXT)

                captureSeq += 1
                let capID = "mac-cap-\(captureSeq)"
                captureWindows[capID] = obs.window
                if captureWindows.count > 64 {
                    captureWindows.removeValue(forKey: "mac-cap-\(captureSeq - 64)")
                }

                let meta = ObservePayload(
                    captureID: capID,
                    windowID: obs.window.windowID,
                    pid: obs.window.pid,
                    app: obs.window.app,
                    bundleID: obs.window.bundleID,
                    title: obs.window.title,
                    location: obs.window.title.isEmpty ? obs.window.app : "\(obs.window.app) — \(obs.window.title)",
                    width: Int(obs.window.width.rounded()),
                    height: Int(obs.window.height.rounded()),
                    axTree: obs.axTree
                )
                return .object([
                    "content": .array([
                        .object([
                            "type": .string("text"),
                            "text": .string(encodeCodable(meta)),
                        ]),
                        .object([
                            "type": .string("image"),
                            "data": .string(obs.pngData.base64EncodedString()),
                            "mimeType": .string("image/png"),
                        ]),
                    ]),
                    "isError": .bool(false),
                ])

            case "act_window":
                guard let action = args["action"]?.stringValue, !action.isEmpty else {
                    return textToolResult("action is required", isError: true)
                }
                let actionArgs = args["args"]?.objectValue ?? [:]
                var selector = parseSelector(args: args)
                // If caller supplied capture_id without explicit window_id, reuse the
                // observed window_id so actions stay pinned to the observed window.
                if selector.windowID == nil,
                   let capID = args["capture_id"]?.stringValue,
                   let pinned = captureWindows[capID] {
                    selector = WindowSelector(windowID: pinned.windowID, pid: pinned.pid, app: selector.app)
                }

                let (window, msg) = try await backend.actWindow(selector: selector, action: action, args: actionArgs)
                let payload = ActPayload(
                    ok: true,
                    action: action,
                    message: msg,
                    windowID: window.windowID,
                    app: window.app
                )
                return textToolResult(encodeCodable(payload), isError: false)

            case "start_recording":
                guard let outputPath = args["output_path"]?.stringValue, !outputPath.isEmpty else {
                    return textToolResult("output_path is required", isError: true)
                }
                let fps = args["fps"]?.intValue ?? 10
                let selector = parseSelector(args: args)
                let window = try await backend.resolveWindow(selector: selector)
                let res = try await backend.startRecording(window: window, outputPath: outputPath, fps: fps)
                return textToolResult(encodeCodable(res), isError: false)

            case "stop_recording":
                let res = try await backend.stopRecording()
                return textToolResult(encodeCodable(res), isError: false)

            default:
                return textToolResult("Unknown tool: \(name)", isError: true)
            }
        } catch {
            return textToolResult(error.localizedDescription, isError: true)
        }
    }

    private func parseSelector(args: [String: JSONValue]) -> WindowSelector {
        let wid = args["window_id"]?.intValue.map { UInt32($0) }
        let pid = args["pid"]?.intValue.map { Int32($0) }
        let app = args["app"]?.stringValue
        return WindowSelector(windowID: wid, pid: pid, app: app)
    }

    private func textToolResult(_ text: String, isError: Bool) -> JSONValue {
        .object([
            "content": .array([
                .object([
                    "type": .string("text"),
                    "text": .string(text),
                ]),
            ]),
            "isError": .bool(isError),
        ])
    }

    private func successResponse(id: JSONValue, result: JSONValue) -> JSONValue {
        .object([
            "jsonrpc": .string("2.0"),
            "id": id,
            "result": result,
        ])
    }

    private func errorResponse(id: JSONValue, code: Int, message: String) -> JSONValue {
        .object([
            "jsonrpc": .string("2.0"),
            "id": id,
            "error": .object([
                "code": .int(code),
                "message": .string(message),
            ]),
        ])
    }

    private func encodeJSON(_ value: JSONValue) -> String {
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? enc.encode(value), let str = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return str
    }

    private func encodeCodable<T: Encodable>(_ value: T) -> String {
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? enc.encode(value), let str = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return str
    }

    private static let toolDefinitions: [JSONValue] = [
        .object([
            "name": .string("doctor"),
            "description": .string("Run a comprehensive macOS TCC diagnostic (responsible parent app, code signature stability, Accessibility, Post Event, Screen Recording, window count, and AX probe)."),
            "annotations": .object(["readOnlyHint": .bool(true)]),
            "inputSchema": .object([
                "type": .string("object"),
                "properties": .object([:]),
            ]),
        ]),
        .object([
            "name": .string("permissions_status"),
            "description": .string("Check macOS Accessibility and Screen Recording TCC permissions and return setup guidance."),
            "annotations": .object(["readOnlyHint": .bool(true)]),
            "inputSchema": .object([
                "type": .string("object"),
                "properties": .object([
                    "prompt": .object([
                        "type": .string("boolean"),
                        "description": .string("If true, trigger macOS system permission prompts when not yet granted."),
                    ]),
                ]),
            ]),
        ]),
        .object([
            "name": .string("list_windows"),
            "description": .string("List visible on-screen macOS application windows with window_id, pid, app, bundle_id, title, and bounds."),
            "annotations": .object(["readOnlyHint": .bool(true)]),
            "inputSchema": .object([
                "type": .string("object"),
                "properties": .object([:]),
            ]),
        ]),
        .object([
            "name": .string("observe_window"),
            "description": .string("Capture a synchronized PNG screenshot and optional AXUIElement accessibility tree for a macOS window (selected by window_id, pid, app name/bundle_id, or frontmost)."),
            "annotations": .object(["readOnlyHint": .bool(true)]),
            "inputSchema": .object([
                "type": .string("object"),
                "properties": .object([
                    "window_id": .object(["type": .string("integer"), "description": .string("CGWindowID from list_windows")]),
                    "pid": .object(["type": .string("integer"), "description": .string("Target macOS process ID")]),
                    "app": .object(["type": .string("string"), "description": .string("Target application name or bundle ID (e.g. Calculator or com.ghchinoy.elvish)")]),
                    "include_axt": .object(["type": .string("boolean"), "description": .string("Include bounded macOS AXUIElement semantic tree")]),
                ]),
            ]),
        ]),
        .object([
            "name": .string("act_window"),
            "description": .string("Dispatch a Gemini ENVIRONMENT_DESKTOP or direct Accessibility action (click, ax_press, ax_set_value, double_click, triple_click, right_click, type, press_key, hotkey, scroll, drag_and_drop, move, wait) to a macOS application window."),
            "annotations": .object(["destructiveHint": .bool(true)]),
            "inputSchema": .object([
                "type": .string("object"),
                "required": .array([.string("action")]),
                "properties": .object([
                    "action": .object(["type": .string("string"), "description": .string("Desktop or Accessibility action name")]),
                    "args": .object(["type": .string("object"), "description": .string("Window-relative pixel or Accessibility target arguments")]),
                    "capture_id": .object(["type": .string("string"), "description": .string("Optional capture_id from observe_window to pin the target window")]),
                    "window_id": .object(["type": .string("integer"), "description": .string("Optional explicit CGWindowID")]),
                    "pid": .object(["type": .string("integer"), "description": .string("Optional explicit PID")]),
                    "app": .object(["type": .string("string"), "description": .string("Optional target application name or bundle ID")]),
                ]),
            ]),
        ]),
        .object([
            "name": .string("start_recording"),
            "description": .string("Start native ScreenCaptureKit SCStream H.264 MP4 recording of the targeted macOS window."),
            "annotations": .object(["destructiveHint": .bool(true)]),
            "inputSchema": .object([
                "type": .string("object"),
                "required": .array([.string("output_path")]),
                "properties": .object([
                    "output_path": .object(["type": .string("string"), "description": .string("Destination .mp4 file path (typically sessions/<id>/session.mp4)")]),
                    "fps": .object(["type": .string("integer"), "description": .string("Target frame rate (1-30, default 10)")]),
                    "window_id": .object(["type": .string("integer"), "description": .string("Optional explicit CGWindowID")]),
                    "pid": .object(["type": .string("integer"), "description": .string("Optional explicit PID")]),
                    "app": .object(["type": .string("string"), "description": .string("Optional target application name or bundle ID")]),
                ]),
            ]),
        ]),
        .object([
            "name": .string("stop_recording"),
            "description": .string("Stop active SCStream window recording, finalize session.mp4, and return frame count."),
            "annotations": .object(["destructiveHint": .bool(true)]),
            "inputSchema": .object([
                "type": .string("object"),
                "properties": .object([:]),
            ]),
        ]),
    ]
}

private struct WindowsListPayload: Encodable {
    let count: Int
    let windows: [WindowInfo]
}

private struct ObservePayload: Encodable {
    let captureID: String
    let windowID: UInt32
    let pid: Int32
    let app: String
    let bundleID: String
    let title: String
    let location: String
    let width: Int
    let height: Int
    let axTree: [AXNode]?

    enum CodingKeys: String, CodingKey {
        case captureID = "capture_id"
        case windowID = "window_id"
        case pid
        case app
        case bundleID = "bundle_id"
        case title
        case location
        case width
        case height
        case axTree = "ax_tree"
    }
}

private struct ActPayload: Encodable {
    let ok: Bool
    let action: String
    let message: String
    let windowID: UInt32
    let app: String

    enum CodingKeys: String, CodingKey {
        case ok
        case action
        case message
        case windowID = "window_id"
        case app
    }
}
