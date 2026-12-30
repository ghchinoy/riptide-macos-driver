// Copyright 2026 Google LLC
// Licensed under the Apache License, Version 2.0

import Foundation

public enum CheckStatus: String, Sendable, Codable, Equatable {
    case pass
    case warn
    case fail
}

public struct DoctorCheck: Sendable, Codable, Equatable {
    public let id: String
    public let name: String
    public let status: CheckStatus
    public let detail: String
    public let remediation: String?

    public init(id: String, name: String, status: CheckStatus, detail: String, remediation: String? = nil) {
        self.id = id
        self.name = name
        self.status = status
        self.detail = detail
        self.remediation = remediation
    }
}

public struct CodeSignatureInfo: Sendable, Codable, Equatable {
    public let signed: Bool
    public let adHoc: Bool
    public let identifier: String
    public let authority: String
    public let summary: String

    enum CodingKeys: String, CodingKey {
        case signed
        case adHoc = "ad_hoc"
        case identifier
        case authority
        case summary
    }

    public init(signed: Bool, adHoc: Bool, identifier: String, authority: String, summary: String) {
        self.signed = signed
        self.adHoc = adHoc
        self.identifier = identifier
        self.authority = authority
        self.summary = summary
    }
}

public struct DoctorReport: Sendable, Codable, Equatable {
    public let ready: Bool
    public let executablePath: String
    public let responsibleApp: ResponsibleAppInfo?
    public let codeSignature: CodeSignatureInfo
    public let permissions: PermissionsReport
    public let visibleWindowCount: Int
    public let checks: [DoctorCheck]

    enum CodingKeys: String, CodingKey {
        case ready
        case executablePath = "executable_path"
        case responsibleApp = "responsible_app"
        case codeSignature = "code_signature"
        case permissions
        case visibleWindowCount = "visible_window_count"
        case checks
    }

    public init(
        ready: Bool,
        executablePath: String,
        responsibleApp: ResponsibleAppInfo?,
        codeSignature: CodeSignatureInfo,
        permissions: PermissionsReport,
        visibleWindowCount: Int,
        checks: [DoctorCheck]
    ) {
        self.ready = ready
        self.executablePath = executablePath
        self.responsibleApp = responsibleApp
        self.codeSignature = codeSignature
        self.permissions = permissions
        self.visibleWindowCount = visibleWindowCount
        self.checks = checks
    }

    public func formatHuman() -> String {
        var lines: [String] = []
        lines.append("Riptide macOS Driver Doctor (\(MCPServer.serverVersion))")
        lines.append(String(repeating: "─", count: 56))
        lines.append("Executable:      \(executablePath)")
        if let app = responsibleApp {
            let bid = app.bundleID.isEmpty ? "" : " (\(app.bundleID))"
            lines.append("Responsible App: \(app.name)\(bid) -> \(app.bundlePath)")
        } else {
            lines.append("Responsible App: (none detected — standalone binary)")
        }
        lines.append("Code Signature:  \(codeSignature.summary)")
        lines.append("")

        for c in checks {
            let icon: String
            switch c.status {
            case .pass: icon = "✓"
            case .warn: icon = "!"
            case .fail: icon = "✗"
            }
            lines.append("  [\(icon)] \(c.name): \(c.detail)")
            if let rem = c.remediation, !rem.isEmpty {
                lines.append("      -> \(rem)")
            }
        }

        lines.append("")
        if ready {
            lines.append("Status: READY — all macOS TCC permissions and probes passed.")
        } else {
            lines.append("Status: NOT READY — run `riptide-macos-driver setup` for guided TCC configuration.")
        }
        return lines.joined(separator: "\n")
    }
}

public enum DriverDoctor {
    /// Runs a full macOS diagnostic pass covering responsible-app attribution,
    /// code signing stability, all 3 TCC gates, and a live window + AX probe.
    public static func run(backend: any DriverBackend = LiveMacOSBackend()) -> DoctorReport {
        let exePath = CommandLine.arguments.first.map {
            URL(fileURLWithPath: $0).standardizedFileURL.path
        } ?? ""
        let sig = inspectCodeSignature(path: exePath)
        let perms = backend.checkPermissions(prompt: false)
        let windows = backend.listWindows()

        let targetLabel: String
        if let app = perms.responsibleApp {
            targetLabel = "\(app.name) (\(app.bundlePath))"
        } else {
            targetLabel = "your terminal app or RiptideMacOSDriver.app"
        }

        var checks: [DoctorCheck] = []

        checks.append(DoctorCheck(
            id: "accessibility",
            name: "Accessibility (AXIsProcessTrusted)",
            status: perms.accessibility ? .pass : .fail,
            detail: perms.accessibility ? "GRANTED" : "MISSING",
            remediation: perms.accessibility ? nil :
                "Add \(targetLabel) in System Settings -> Privacy & Security -> Accessibility (open \"\(PermissionsChecker.accessibilitySettingsURL)\")."
        ))

        checks.append(DoctorCheck(
            id: "post_event",
            name: "CGEvent Post Event (CGPreflightPostEventAccess)",
            status: perms.postEvent ? .pass : .fail,
            detail: perms.postEvent ? "GRANTED" : "MISSING",
            remediation: perms.postEvent ? nil :
                (perms.accessibility
                    ? "Accessibility is enabled but Post Event is still denied. Fully quit (Cmd+Q) and reopen \(targetLabel) so macOS refreshes TCC Post Event trust."
                    : "Grant Accessibility to \(targetLabel), then quit and reopen it.")
        ))

        checks.append(DoctorCheck(
            id: "screen_recording",
            name: "Screen Recording (ScreenCaptureKit)",
            status: perms.screenRecording ? .pass : .fail,
            detail: perms.screenRecording ? "GRANTED" : "MISSING",
            remediation: perms.screenRecording ? nil :
                "Add \(targetLabel) in System Settings -> Privacy & Security -> Screen & System Audio Recording (open \"\(PermissionsChecker.screenRecordingSettingsURL)\")."
        ))

        if !sig.signed {
            checks.append(DoctorCheck(
                id: "code_signature",
                name: "Code Signature Stability",
                status: .warn,
                detail: "Unsigned binary",
                remediation: "Run `make bundle` to package dist/RiptideMacOSDriver.app, or grant TCC to your stable terminal app (\(targetLabel))."
            ))
        } else if sig.adHoc {
            checks.append(DoctorCheck(
                id: "code_signature",
                name: "Code Signature Stability",
                status: .warn,
                detail: "Ad-hoc signed (\(sig.identifier)) — rebuilds change CDHash",
                remediation: "Grant TCC to \(targetLabel) (whose signature stays stable across driver rebuilds), or set SIGN_IDENTITY=\"<Local Cert>\" when running `make bundle`."
            ))
        } else {
            checks.append(DoctorCheck(
                id: "code_signature",
                name: "Code Signature Stability",
                status: .pass,
                detail: "Signed by \(sig.authority) (\(sig.identifier))"
            ))
        }

        checks.append(DoctorCheck(
            id: "window_enumeration",
            name: "Window Enumeration (CGWindowList)",
            status: windows.isEmpty ? .warn : .pass,
            detail: "\(windows.count) visible application window(s)",
            remediation: windows.isEmpty ? "Open at least one macOS application window (e.g. Calculator)." : nil
        ))

        var axProbeFailed = false
        if perms.accessibility,
           let sampleWin = windows.first(where: { $0.bundleID.hasPrefix("com.apple.") }) ?? windows.first {
            let probe = backend.probeAXTree(window: sampleWin, maxDepth: 6, maxNodes: 25)
            if probe.apiDisabled {
                axProbeFailed = true
                checks.append(DoctorCheck(
                    id: "ax_probe",
                    name: "Live AXUIElement Probe",
                    status: .fail,
                    detail: "AXError.apiDisabled (\(probe.axErrorCode)) on \(sampleWin.app)",
                    remediation: "macOS WindowServer rejected AXUIElement queries even though AXIsProcessTrusted() returned true. Add \(targetLabel) in System Settings -> Privacy & Security -> Accessibility (use Cmd+Shift+G in the file picker to paste the exact .app path), then restart it."
                ))
            } else {
                checks.append(DoctorCheck(
                    id: "ax_probe",
                    name: "Live AXUIElement Probe",
                    status: probe.nodes.isEmpty ? .warn : .pass,
                    detail: "Sampled \(probe.nodes.count) AX node(s) from \(sampleWin.app)",
                    remediation: probe.nodes.isEmpty ? "Window '\(sampleWin.app)' exposed 0 AX nodes at depth 6 (some custom-rendered apps only expose minimal AX trees)." : nil
                ))
            }
        }

        return DoctorReport(
            ready: perms.ready && !axProbeFailed,
            executablePath: exePath,
            responsibleApp: perms.responsibleApp,
            codeSignature: sig,
            permissions: perms,
            visibleWindowCount: windows.count,
            checks: checks
        )
    }

    /// Parses the stderr output of `codesign -dvv <path>`.
    public static func parseCodesignOutput(_ output: String, exitCode: Int32) -> CodeSignatureInfo {
        if exitCode != 0 || output.contains("code object is not signed at all") {
            return CodeSignatureInfo(signed: false, adHoc: false, identifier: "", authority: "", summary: "unsigned")
        }

        var identifier = ""
        var authority = ""
        var adHoc = false

        for rawLine in output.split(separator: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("Identifier=") {
                identifier = String(line.dropFirst("Identifier=".count))
            } else if line.hasPrefix("Signature=adhoc") {
                adHoc = true
            } else if line.hasPrefix("Authority=") && authority.isEmpty {
                authority = String(line.dropFirst("Authority=".count))
            }
        }

        if adHoc {
            return CodeSignatureInfo(
                signed: true,
                adHoc: true,
                identifier: identifier,
                authority: "",
                summary: "ad-hoc (\(identifier.isEmpty ? "unnamed" : identifier))"
            )
        }
        let authLabel = authority.isEmpty ? "signed" : authority
        return CodeSignatureInfo(
            signed: true,
            adHoc: false,
            identifier: identifier,
            authority: authority,
            summary: "\(authLabel) (\(identifier))"
        )
    }

    private static func inspectCodeSignature(path: String) -> CodeSignatureInfo {
        guard !path.isEmpty else {
            return CodeSignatureInfo(signed: false, adHoc: false, identifier: "", authority: "", summary: "unknown")
        }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        proc.arguments = ["-dvv", path]
        let errPipe = Pipe()
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = errPipe
        do {
            try proc.run()
            proc.waitUntilExit()
            let data = errPipe.fileHandleForReading.readDataToEndOfFile()
            let text = String(data: data, encoding: .utf8) ?? ""
            return parseCodesignOutput(text, exitCode: proc.terminationStatus)
        } catch {
            return CodeSignatureInfo(signed: false, adHoc: false, identifier: "", authority: "", summary: "unavailable")
        }
    }
}
