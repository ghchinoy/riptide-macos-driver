// Copyright 2026 Google LLC
// Licensed under the Apache License, Version 2.0

import Foundation
import RiptideMacOSDriverCore

@main
struct RiptideMacOSDriverCLI {
    static func main() async {
        let args = Array(CommandLine.arguments.dropFirst())
        let command = args.first ?? "help"

        switch command {
        case "mcp":
            let server = MCPServer()
            await server.runStdio()

        case "doctor":
            let report = DriverDoctor.run()
            if args.contains("--json") {
                printJSON(report)
            } else {
                print(report.formatHuman())
            }
            if !report.ready {
                Foundation.exit(2)
            }

        case "setup":
            await runInteractiveSetup(args: args)

        case "permissions":
            let prompt = args.contains("--prompt")
            let report = PermissionsChecker.check(prompt: prompt)
            if args.contains("--json") {
                printJSON(report)
            } else {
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
            if !report.ready {
                Foundation.exit(2)
            }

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

    private static func runInteractiveSetup(args: [String]) async {
        var timeoutSeconds = 90
        if let idx = args.firstIndex(of: "--timeout"), idx + 1 < args.count, let parsed = Int(args[idx + 1]), parsed > 0 {
            timeoutSeconds = parsed
        }

        let initial = DriverDoctor.run()
        print(initial.formatHuman())
        if initial.ready {
            return
        }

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

        if afterPrompt.accessibility && !afterPrompt.postEvent {
            print("")
            print("NOTE: Accessibility is already checked, yet Post Event is still false.")
            print("macOS often requires quitting (Cmd+Q) and reopening your terminal app once after enabling Accessibility so CGEvent Post Event trust refreshes.")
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
        print("Timed out waiting for all 3 permissions. If you just enabled Accessibility, fully quit (Cmd+Q) and reopen your terminal app, then verify with:")
        print("  riptide-macos-driver doctor")
        Foundation.exit(2)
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
          riptide-macos-driver doctor [--json]       Run full TCC, responsible-app, codesign, and AX diagnostics
          riptide-macos-driver setup [--timeout 90]  Guided interactive macOS TCC setup (opens Settings + polls)
          riptide-macos-driver mcp                   Run stdio MCP server (used by Riptide --driver macos)
          riptide-macos-driver permissions [--prompt] [--json]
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
