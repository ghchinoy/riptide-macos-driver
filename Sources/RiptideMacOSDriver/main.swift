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

        case "permissions":
            let prompt = args.contains("--prompt")
            let report = PermissionsChecker.check(prompt: prompt)
            if args.contains("--json") {
                printJSON(report)
            } else {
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
          riptide-macos-driver mcp                   Run stdio MCP server (used by Riptide --driver macos)
          riptide-macos-driver permissions [--prompt] [--json]
                                                     Check or prompt for macOS TCC permissions
          riptide-macos-driver windows [--json]      List visible on-screen macOS windows
          riptide-macos-driver --version             Print version

        Use with Riptide:
          riptide run --driver macos --target-app Calculator --prompt "Compute 42 * 17"

        Register standalone with Antigravity:
          agy mcp add riptide-macos "$(command -v riptide-macos-driver)" mcp
        """
        print(text)
    }
}
