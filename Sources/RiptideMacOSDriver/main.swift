// Copyright 2026 Google LLC
// Licensed under the Apache License, Version 2.0

import Darwin
import Foundation
import RiptideMacOSDriverCore

@main
struct RiptideMacOSDriverCLI {
    static func main() async {
        let args = Array(CommandLine.arguments.dropFirst())
        let command = args.first ?? "help"
        let socketPath = stringOption("--socket", in: args) ?? AgentIPC.defaultSocketPath()
        let forceDirect = args.contains("--direct")
            || ProcessInfo.processInfo.environment["RIPTIDE_MACOS_DRIVER_DIRECT"] == "1"
        let forceProxy = args.contains("--proxy")
            || args.contains("--app")
            || ProcessInfo.processInfo.environment["RIPTIDE_MACOS_DRIVER_PROXY"] == "1"

        switch command {
        case "mcp":
            await runMCP(socketPath: socketPath, forceDirect: forceDirect, forceProxy: forceProxy)

        case "agent":
            await runAgentCommand(args: Array(args.dropFirst()), socketPath: socketPath)

        case "doctor":
            await runDoctorCommand(args: args, socketPath: socketPath, forceDirect: forceDirect, forceProxy: forceProxy)

        case "setup":
            await runInteractiveSetup(args: args, socketPath: socketPath, forceDirect: forceDirect, forceProxy: forceProxy)

        case "permissions":
            await runPermissionsCommand(args: args, socketPath: socketPath, forceDirect: forceDirect, forceProxy: forceProxy)

        case "windows":
            let windows = WindowManager.listWindows()
            if args.contains("--json") {
                printJSON(windows)
            } else if windows.isEmpty {
                print("No visible application windows found.")
            } else {
                for w in windows {
                    let front = w.isFrontmost ? "*" : " "
                    let size = "\(Int(w.width))x\(Int(w.height))"
                    print("\(front) [\(w.windowID)] pid=\(w.pid) \(w.app) (\(w.bundleID)) \(size) \(w.title)")
                }
            }

        case "--version", "-v", "version":
            print("\(MCPServer.serverName) \(MCPServer.serverVersion)")

        default:
            printUsage()
        }
    }

    private static func runMCP(socketPath: String, forceDirect: Bool, forceProxy: Bool) async {
        let shouldProxy: Bool
        if forceDirect {
            shouldProxy = false
        } else if forceProxy {
            shouldProxy = true
        } else {
            shouldProxy = !PermissionsChecker.hasLocalExecutionTrust() && AgentIPC.findAppBundle() != nil
        }

        if shouldProxy {
            do {
                let appURL = try AgentIPC.ensureAgentRunning(socketPath: socketPath)
                writeStderr("[riptide-macos-driver] bridging mcp stdio -> Aqua agent (\(appURL.path)) at \(socketPath)")
                try AgentIPC.bridgeStdio(socketPath: socketPath)
                return
            } catch {
                writeStderr("[riptide-macos-driver] warning: Aqua agent proxy failed (\(error.localizedDescription)); falling back to direct stdio")
            }
        }

        let server = MCPServer()
        await server.runStdio()
    }

    private static func runAgentCommand(args: [String], socketPath: String) async {
        let sub = args.first
        switch sub {
        case "status":
            let meta = AgentIPC.readMetadata(socketPath: socketPath)
            let alive = AgentIPC.canConnect(socketPath: socketPath)
            if args.contains("--json") {
                let status = AgentStatusPayload(running: alive, socketPath: socketPath, metadata: meta)
                printJSON(status)
            } else if alive, let meta {
                print("Aqua Agent: RUNNING (pid=\(meta.pid), version=\(meta.version))")
                print("Bundle:     \(meta.bundlePath)")
                print("Socket:     \(meta.socketPath)")
            } else {
                print("Aqua Agent: NOT RUNNING (socket=\(socketPath))")
            }
            if !alive {
                Foundation.exit(1)
            }

        case "stop":
            AgentIPC.stopAgent(socketPath: socketPath)
            print("Stopped Aqua agent (\(socketPath)).")

        default:
            // Long-lived LaunchServices agent listener on `socketPath`.
            let server = AgentSocketServer(socketPath: socketPath)
            do {
                try server.startListening()
            } catch {
                writeStderr("Failed to start Aqua agent socket at \(socketPath): \(error.localizedDescription)")
                Foundation.exit(1)
            }

            // Ensure socket/lock cleanup on SIGTERM or SIGINT.
            signal(SIGTERM, SIG_IGN)
            signal(SIGINT, SIG_IGN)
            let termSrc = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global())
            let intSrc = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
            let shutdown: @Sendable () -> Void = {
                server.stop()
                Foundation.exit(0)
            }
            termSrc.setEventHandler(handler: shutdown)
            intSrc.setEventHandler(handler: shutdown)
            termSrc.resume()
            intSrc.resume()

            await server.acceptLoop()
            server.stop()
        }
    }

    private static func runDoctorCommand(args: [String], socketPath: String, forceDirect: Bool, forceProxy: Bool) async {
        let jsonMode = args.contains("--json")
        let local = DriverDoctor.run()

        if !forceDirect && (forceProxy || !local.ready), let appURL = AgentIPC.findAppBundle() {
            if let remote: DoctorReport = try? callAgentDecoded(
                socketPath: socketPath,
                toolName: "doctor",
                type: DoctorReport.self
            ) {
                if jsonMode {
                    printJSON(remote)
                } else {
                    print("Transport: LaunchServices Aqua Agent (\(appURL.path)) -> \(socketPath)")
                    print(remote.formatHuman())
                }
                if !remote.ready {
                    Foundation.exit(2)
                }
                return
            }
        }

        if jsonMode {
            printJSON(local)
        } else {
            print(local.formatHuman())
        }
        if !local.ready {
            Foundation.exit(2)
        }
    }

    private static func runPermissionsCommand(args: [String], socketPath: String, forceDirect: Bool, forceProxy: Bool) async {
        let prompt = args.contains("--prompt")
        let jsonMode = args.contains("--json")
        let local = PermissionsChecker.check(prompt: false)

        if !forceDirect && (forceProxy || !local.ready) && AgentIPC.findAppBundle() != nil {
            if let remote: PermissionsReport = try? callAgentDecoded(
                socketPath: socketPath,
                toolName: "permissions_status",
                arguments: prompt ? ["prompt": .bool(true)] : [:],
                type: PermissionsReport.self
            ) {
                printPermissionsReport(remote, jsonMode: jsonMode)
                if !remote.ready {
                    Foundation.exit(2)
                }
                return
            }
        }

        let report = prompt ? PermissionsChecker.check(prompt: true) : local
        printPermissionsReport(report, jsonMode: jsonMode)
        if !report.ready {
            Foundation.exit(2)
        }
    }

    private static func printPermissionsReport(_ report: PermissionsReport, jsonMode: Bool) {
        if jsonMode {
            printJSON(report)
            return
        }
        if let app = report.responsibleApp {
            print("Responsible App:  \(app.name) (\(app.bundlePath))")
        }
        print("Accessibility:    \(report.accessibility ? "GRANTED" : "MISSING")")
        print("Post Event:       \(report.postEvent ? "GRANTED" : "MISSING")")
        print("Screen Recording: \(report.screenRecording ? "GRANTED" : "MISSING")")
        if !report.guidance.isEmpty {
            print("")
            for line in report.guidance {
                print("  - \(line)")
            }
        }
    }

    private static func runInteractiveSetup(args: [String], socketPath: String, forceDirect: Bool, forceProxy: Bool) async {
        let timeoutSeconds = intOption("--timeout", in: args) ?? 90
        let localInitial = DriverDoctor.run()
        if !forceProxy && localInitial.ready {
            print(localInitial.formatHuman())
            return
        }

        let useAgent = !forceDirect && AgentIPC.findAppBundle() != nil
        if useAgent {
            do {
                let appURL = try AgentIPC.ensureAgentRunning(socketPath: socketPath)
                let agentDoctor = try callAgentDecoded(socketPath: socketPath, toolName: "doctor", type: DoctorReport.self)
                print("Using LaunchServices Aqua Agent: \(appURL.path)")
                print(agentDoctor.formatHuman())
                if agentDoctor.ready {
                    return
                }

                print("")
                print("Starting guided macOS TCC setup for \(appURL.path)...")
                let afterPrompt = try callAgentDecoded(
                    socketPath: socketPath,
                    toolName: "permissions_status",
                    arguments: ["prompt": .bool(true)],
                    type: PermissionsReport.self
                )
                if afterPrompt.ready {
                    print("✓ All macOS TCC permissions granted!")
                    return
                }

                print("")
                print("Add this bundle via '+' in System Settings if it is not already checked:")
                print("  -> \(appURL.path)")
                print("  (Tip: press Cmd+Shift+G in the file picker to paste the exact path.)")

                if !afterPrompt.accessibility || !afterPrompt.postEvent {
                    print("Opening System Settings -> Privacy & Security -> Accessibility...")
                    openURL(PermissionsChecker.accessibilitySettingsURL)
                }
                if !afterPrompt.screenRecording {
                    print("Opening System Settings -> Privacy & Security -> Screen & System Audio Recording...")
                    openURL(PermissionsChecker.screenRecordingSettingsURL)
                }

                print("")
                print("Waiting up to \(timeoutSeconds)s for permissions to flip to GRANTED (Ctrl+C to stop)...")
                var lastState = (afterPrompt.accessibility, afterPrompt.postEvent, afterPrompt.screenRecording)
                let deadline = Date().addingTimeInterval(TimeInterval(timeoutSeconds))
                while Date() < deadline {
                    try? await Task.sleep(for: .milliseconds(1500))
                    if let cur = try? callAgentDecoded(
                        socketPath: socketPath,
                        toolName: "permissions_status",
                        type: PermissionsReport.self
                    ) {
                        let curState = (cur.accessibility, cur.postEvent, cur.screenRecording)
                        if curState != lastState {
                            print("  Update -> Accessibility=\(cur.accessibility ? "GRANTED" : "MISSING")  PostEvent=\(cur.postEvent ? "GRANTED" : "MISSING")  ScreenRecording=\(cur.screenRecording ? "GRANTED" : "MISSING")")
                            lastState = curState
                        }
                        if cur.ready {
                            // Restart agent once if Post Event just became active so AX/Event caches refresh.
                            AgentIPC.stopAgent(socketPath: socketPath)
                            _ = try? AgentIPC.ensureAgentRunning(socketPath: socketPath)
                            let finalDoctor = try? callAgentDecoded(socketPath: socketPath, toolName: "doctor", type: DoctorReport.self)
                            print("")
                            print("✓ All macOS permissions are GRANTED! You are ready to run `riptide run --driver macos ...`.")
                            if let finalDoctor, !finalDoctor.ready {
                                print("Note: run `riptide-macos-driver doctor` once more to confirm AXUIElement readiness.")
                            }
                            return
                        }
                    }
                }

                print("")
                print("Timed out waiting for all 3 permissions. Once enabled in System Settings, verify with:")
                print("  riptide-macos-driver doctor")
                Foundation.exit(2)
            } catch {
                writeStderr("[riptide-macos-driver] warning: Aqua agent setup fallback (\(error.localizedDescription))")
            }
        }

        print(localInitial.formatHuman())
        print("")
        print("Starting guided macOS TCC setup...")
        let afterPrompt = PermissionsChecker.check(prompt: true)
        if afterPrompt.ready {
            print("✓ All macOS TCC permissions granted!")
            return
        }

        if let app = afterPrompt.responsibleApp {
            print("")
            print("IMPORTANT — macOS attributes child-process TCC permissions to your enclosing app:")
            print("  -> \(app.name)  (\(app.bundlePath))")
            print("In System Settings, click '+' and select \(app.bundlePath) if it is not listed.")
        }

        if !afterPrompt.accessibility || !afterPrompt.postEvent {
            print("Opening System Settings -> Privacy & Security -> Accessibility...")
            openURL(PermissionsChecker.accessibilitySettingsURL)
        }
        if !afterPrompt.screenRecording {
            print("Opening System Settings -> Privacy & Security -> Screen & System Audio Recording...")
            openURL(PermissionsChecker.screenRecordingSettingsURL)
        }

        print("")
        print("Waiting up to \(timeoutSeconds)s for permissions to flip to GRANTED (Ctrl+C to stop)...")
        var lastState = (afterPrompt.accessibility, afterPrompt.postEvent, afterPrompt.screenRecording)
        let deadline = Date().addingTimeInterval(TimeInterval(timeoutSeconds))
        while Date() < deadline {
            try? await Task.sleep(for: .milliseconds(1500))
            let cur = PermissionsChecker.check(prompt: false)
            let curState = (cur.accessibility, cur.postEvent, cur.screenRecording)
            if curState != lastState {
                print("  Update -> Accessibility=\(cur.accessibility ? "GRANTED" : "MISSING")  PostEvent=\(cur.postEvent ? "GRANTED" : "MISSING")  ScreenRecording=\(cur.screenRecording ? "GRANTED" : "MISSING")")
                lastState = curState
            }
            if cur.ready {
                print("")
                print("✓ All macOS permissions are GRANTED! You are ready to run `riptide run --driver macos ...`.")
                return
            }
        }

        print("")
        print("Timed out waiting for all 3 permissions. Verify with: riptide-macos-driver doctor")
        Foundation.exit(2)
    }

    private static func callAgentDecoded<T: Decodable>(
        socketPath: String,
        toolName: String,
        arguments: [String: JSONValue] = [:],
        type: T.Type
    ) throws -> T {
        _ = try AgentIPC.ensureAgentRunning(socketPath: socketPath)
        let rpc = try AgentIPC.callSingleTool(socketPath: socketPath, toolName: toolName, arguments: arguments)
        let text = rpc["result"]?
            .objectValue?["content"]?
            .arrayValue?
            .first?
            .objectValue?["text"]?
            .stringValue ?? ""
        return try JSONDecoder().decode(T.self, from: Data(text.utf8))
    }

    private static func stringOption(_ flag: String, in args: [String]) -> String? {
        guard let idx = args.firstIndex(of: flag), idx + 1 < args.count else {
            return nil
        }
        return args[idx + 1]
    }

    private static func intOption(_ flag: String, in args: [String]) -> Int? {
        guard let raw = stringOption(flag, in: args), let val = Int(raw), val > 0 else {
            return nil
        }
        return val
    }

    private static func writeStderr(_ line: String) {
        if let data = (line + "\n").data(using: .utf8) {
            FileHandle.standardError.write(data)
        }
    }

    private static func openURL(_ raw: String) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        proc.arguments = [raw]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try? proc.run()
    }

    private static func printJSON<T: Encodable>(_ value: T) {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        if let data = try? enc.encode(value), let str = String(data: data, encoding: .utf8) {
            print(str)
        }
    }

    private static func printUsage() {
        let text = """
        riptide-macos-driver \(MCPServer.serverVersion) — Native macOS MCP Desktop Driver for Riptide

        Usage:
          riptide-macos-driver doctor [--direct | --app] [--json]
                                                     Run TCC, responsible-app, codesign, and AX diagnostics (auto-checks Aqua agent)
          riptide-macos-driver setup [--direct | --app] [--timeout 90]
                                                     Guided interactive macOS TCC setup (opens Settings + polls)
          riptide-macos-driver mcp [--direct | --proxy] [--socket PATH]
                                                     Run MCP stdio server (auto-bridges to Aqua RiptideMacOSDriver.app when needed)
          riptide-macos-driver agent [status | stop] [--socket PATH]
                                                     Run or manage the LaunchServices Aqua helper agent
          riptide-macos-driver permissions [--direct | --app] [--prompt] [--json]
                                                     Check or prompt for macOS TCC permissions
          riptide-macos-driver windows [--json]      List visible on-screen macOS windows
          riptide-macos-driver --version             Print version

        Use with Riptide:
          riptide run --driver macos --target-app Calculator --prompt "Calculate 42 * 17"

        Register standalone with Antigravity:
          agy mcp add riptide-macos "$(command -v riptide-macos-driver)" mcp
        """
        print(text)
    }
}

private struct AgentStatusPayload: Encodable {
    let running: Bool
    let socketPath: String
    let metadata: AgentMetadata?

    enum CodingKeys: String, CodingKey {
        case running
        case socketPath = "socket_path"
        case metadata
    }
}
