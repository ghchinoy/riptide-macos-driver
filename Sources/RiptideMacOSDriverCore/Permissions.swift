// Copyright 2026 Google LLC
// Licensed under the Apache License, Version 2.0

import AppKit
import ApplicationServices
import CoreGraphics
import Darwin
import Foundation

public struct ResponsibleAppInfo: Sendable, Codable, Equatable {
    public let name: String
    public let bundleID: String
    public let bundlePath: String
    public let pid: Int32

    enum CodingKeys: String, CodingKey {
        case name
        case bundleID = "bundle_id"
        case bundlePath = "bundle_path"
        case pid
    }

    public init(name: String, bundleID: String, bundlePath: String, pid: Int32) {
        self.name = name
        self.bundleID = bundleID
        self.bundlePath = bundlePath
        self.pid = pid
    }
}

public struct PermissionsReport: Sendable, Codable, Equatable {
    public let accessibility: Bool
    public let postEvent: Bool
    public let screenRecording: Bool
    public let ready: Bool
    public let responsibleApp: ResponsibleAppInfo?
    public let guidance: [String]

    enum CodingKeys: String, CodingKey {
        case accessibility
        case postEvent = "post_event"
        case screenRecording = "screen_recording"
        case ready
        case responsibleApp = "responsible_app"
        case guidance
    }

    public init(
        accessibility: Bool,
        postEvent: Bool,
        screenRecording: Bool,
        responsibleApp: ResponsibleAppInfo? = nil,
        guidance: [String]
    ) {
        self.accessibility = accessibility
        self.postEvent = postEvent
        self.screenRecording = screenRecording
        self.ready = accessibility && postEvent && screenRecording
        self.responsibleApp = responsibleApp
        self.guidance = guidance
    }
}

public enum PermissionsChecker {
    public static let accessibilitySettingsURL = "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
    public static let screenRecordingSettingsURL = "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"

    /// Walks the parent PID chain (using `sysctl` so root-owned intermediate
    /// processes such as `/usr/bin/login` do not terminate the walk) to locate
    /// the enclosing `.app` bundle that macOS TCC attributes permissions to when
    /// the driver is launched from a terminal, background terminal server (e.g.,
    /// `Rex Server.app`), or host IDE.
    public static func detectResponsibleApp() -> ResponsibleAppInfo? {
        var pid = getpid()
        var visited: Set<Int32> = []
        var outermostApp: ResponsibleAppInfo?

        for _ in 0..<24 {
            if pid <= 1 || visited.contains(pid) {
                break
            }
            visited.insert(pid)

            if let running = NSRunningApplication(processIdentifier: pid),
               let bundleURL = running.bundleURL,
               bundleURL.pathExtension == "app" {
                let name = running.localizedName ?? bundleURL.deletingPathExtension().lastPathComponent
                outermostApp = ResponsibleAppInfo(
                    name: name,
                    bundleID: running.bundleIdentifier ?? "",
                    bundlePath: bundleURL.path,
                    pid: pid
                )
            } else if let exePath = executablePath(of: pid),
                      let bundle = enclosingAppBundle(forExecutablePath: exePath, pid: pid) {
                outermostApp = bundle
            }

            let parent = parentPID(of: pid)
            if parent <= 1 || parent == pid {
                break
            }
            pid = parent
        }
        return outermostApp
    }

    /// Resolves the enclosing `.app` bundle for an executable path (e.g.
    /// `.../Rex Server.app/Contents/MacOS/rex` -> `Rex Server.app`), reading
    /// `CFBundleIdentifier` and `CFBundleName` from `Info.plist` when present.
    public static func enclosingAppBundle(forExecutablePath path: String, pid: Int32 = 0) -> ResponsibleAppInfo? {
        var url = URL(fileURLWithPath: path).standardizedFileURL
        while url.path != "/" && !url.path.isEmpty {
            if url.pathExtension == "app" {
                let bundle = Bundle(url: url)
                let bundleID = bundle?.bundleIdentifier ?? ""
                let name = (bundle?.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
                    ?? (bundle?.object(forInfoDictionaryKey: "CFBundleName") as? String)
                    ?? url.deletingPathExtension().lastPathComponent
                return ResponsibleAppInfo(
                    name: name,
                    bundleID: bundleID,
                    bundlePath: url.path,
                    pid: pid
                )
            }
            let parent = url.deletingLastPathComponent()
            if parent.path == url.path { break }
            url = parent
        }
        return nil
    }

    /// Returns the canonical path of the currently executing binary via `proc_pidpath(getpid())`,
    /// avoiding bogus CWD-relative paths when invoked by bare name via `PATH`.
    public static func currentExecutablePath() -> String {
        if let realPath = executablePath(of: getpid()), !realPath.isEmpty {
            return URL(fileURLWithPath: realPath).resolvingSymlinksInPath().path
        }
        if let bundleExe = Bundle.main.executableURL {
            return bundleExe.resolvingSymlinksInPath().path
        }
        let arg0 = CommandLine.arguments.first ?? ""
        return arg0.isEmpty ? "" : URL(fileURLWithPath: arg0).standardizedFileURL.path
    }

    private static func executablePath(of pid: Int32) -> String? {
        var buf = [UInt8](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let len = proc_pidpath(pid, &buf, UInt32(buf.count))
        guard len > 0 else { return nil }
        return String(decoding: buf.prefix(Int(len)), as: UTF8.self)
    }

    private static func parentPID(of pid: Int32) -> Int32 {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        guard sysctl(&mib, UInt32(mib.count), &info, &size, nil, 0) == 0, size > 0 else {
            return 0
        }
        return info.kp_eproc.e_ppid
    }

    /// Returns true only if this exact process has Accessibility, Post Event, and Screen Recording
    /// trust and WindowServer does not reject live AX queries (`AXError.apiDisabled`).
    public static func hasLocalExecutionTrust() -> Bool {
        guard AXIsProcessTrusted(),
              CGPreflightPostEventAccess(),
              CGPreflightScreenCaptureAccess() else {
            return false
        }
        let windows = WindowManager.listWindows()
        if let sampleWin = windows.first(where: { $0.bundleID.hasPrefix("com.apple.") }) ?? windows.first {
            let probe = AXTreeExtractor.probe(for: sampleWin, maxDepth: 2, maxNodes: 1)
            if probe.apiDisabled {
                return false
            }
        }
        return true
    }

    /// Checks macOS Accessibility, Post Event (CGEvent synthesis), and Screen Recording TCC permissions.
    /// When `prompt` is true, invokes macOS system consent prompts for any missing grant.
    public static func check(prompt: Bool = false) -> PermissionsReport {
        let axGranted: Bool
        if prompt {
            let key = "AXTrustedCheckOptionPrompt" as CFString
            let options = [key: true] as CFDictionary
            axGranted = AXIsProcessTrustedWithOptions(options)
        } else {
            axGranted = AXIsProcessTrusted()
        }

        let postEventGranted: Bool
        if prompt && !CGPreflightPostEventAccess() {
            postEventGranted = CGRequestPostEventAccess()
        } else {
            postEventGranted = CGPreflightPostEventAccess()
        }

        let screenGranted: Bool
        if prompt && !CGPreflightScreenCaptureAccess() {
            screenGranted = CGRequestScreenCaptureAccess()
        } else {
            screenGranted = CGPreflightScreenCaptureAccess()
        }

        let responsible = detectResponsibleApp()
        let targetHint: String
        if let app = responsible {
            targetHint = "\(app.name) (\(app.bundlePath))"
        } else {
            targetHint = "your terminal/host app or RiptideMacOSDriver.app"
        }

        var guidance: [String] = []
        if !axGranted {
            guidance.append("Grant Accessibility to \(targetHint) in System Settings -> Privacy & Security -> Accessibility (run: open \"\(accessibilitySettingsURL)\").")
        }
        if !postEventGranted {
            if axGranted {
                guidance.append("Post Event access is still denied even though Accessibility is trusted. Quit and reopen \(targetHint) (or toggle it off and back on in Accessibility) so macOS refreshes CGEvent Post Event trust.")
            } else {
                guidance.append("Enable \(targetHint) under Accessibility to grant CGEvent Post Event access, then reopen the terminal.")
            }
        }
        if !screenGranted {
            guidance.append("Grant Screen & System Audio Recording to \(targetHint) in System Settings -> Privacy & Security -> Screen & System Audio Recording (run: open \"\(screenRecordingSettingsURL)\").")
        }

        return PermissionsReport(
            accessibility: axGranted,
            postEvent: postEventGranted,
            screenRecording: screenGranted,
            responsibleApp: responsible,
            guidance: guidance
        )
    }
}
