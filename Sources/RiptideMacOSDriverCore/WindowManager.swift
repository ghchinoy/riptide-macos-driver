// Copyright 2026 Google LLC
// Licensed under the Apache License, Version 2.0

import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

public struct WindowInfo: Sendable, Codable, Equatable {
    public let windowID: UInt32
    public let pid: Int32
    public let app: String
    public let bundleID: String
    public let title: String
    public let x: Double
    public let y: Double
    public let width: Double
    public let height: Double
    public let isFrontmost: Bool

    enum CodingKeys: String, CodingKey {
        case windowID = "window_id"
        case pid
        case app
        case bundleID = "bundle_id"
        case title
        case x
        case y
        case width
        case height
        case isFrontmost = "is_frontmost"
    }

    public init(
        windowID: UInt32,
        pid: Int32,
        app: String,
        bundleID: String,
        title: String,
        x: Double,
        y: Double,
        width: Double,
        height: Double,
        isFrontmost: Bool
    ) {
        self.windowID = windowID
        self.pid = pid
        self.app = app
        self.bundleID = bundleID
        self.title = title
        self.x = x
        self.y = y
        self.width = width
        self.height = height
        self.isFrontmost = isFrontmost
    }

    /// Converts a window-relative pixel coordinate (from Riptide's denormalized
    /// viewport space) into a global macOS CGEvent screen coordinate.
    public func toScreenPoint(localX: Double, localY: Double) -> CGPoint {
        let clampedX = min(max(localX, 0), max(width - 1, 0))
        let clampedY = min(max(localY, 0), max(height - 1, 0))
        return CGPoint(x: x + clampedX, y: y + clampedY)
    }
}

public struct WindowSelector: Sendable, Equatable {
    public let windowID: UInt32?
    public let pid: Int32?
    public let app: String?

    public init(windowID: UInt32? = nil, pid: Int32? = nil, app: String? = nil) {
        self.windowID = windowID
        self.pid = pid
        let trimmed = app?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.app = (trimmed?.isEmpty == false) ? trimmed : nil
    }
}

public enum WindowManagerError: Error, LocalizedError, Sendable {
    case windowNotFound(String)
    case processExited(Int32)

    public var errorDescription: String? {
        switch self {
        case .windowNotFound(let detail):
            return "Target window not found: \(detail)"
        case .processExited(let pid):
            return "Target application process \(pid) is no longer running"
        }
    }
}

public enum WindowManager {
    private static let excludedOwners: Set<String> = [
        "Window Server",
        "Control Center",
        "Notification Center",
        "Dock",
        "SystemUIServer",
        "Spotlight",
    ]

    /// Lists visible, normal-layer on-screen macOS application windows.
    public static func listWindows() -> [WindowInfo] {
        let frontmostPID = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? -1
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let rawList = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return []
        }

        // Cache PID -> bundleID lookups across windows belonging to the same app.
        var bundleCache: [Int32: String] = [:]
        var result: [WindowInfo] = []

        for entry in rawList {
            let layer = entry[kCGWindowLayer as String] as? Int ?? -1
            if layer != 0 { continue }

            guard
                let windowNum = entry[kCGWindowNumber as String] as? UInt32,
                let ownerPID = entry[kCGWindowOwnerPID as String] as? Int32,
                let ownerName = entry[kCGWindowOwnerName as String] as? String,
                !excludedOwners.contains(ownerName),
                let boundsDict = entry[kCGWindowBounds as String] as? NSDictionary,
                let rect = CGRect(dictionaryRepresentation: boundsDict)
            else {
                continue
            }

            if rect.width < 40 || rect.height < 40 {
                continue
            }

            let title = (entry[kCGWindowName as String] as? String) ?? ""
            let bundleID: String
            if let cached = bundleCache[ownerPID] {
                bundleID = cached
            } else {
                let resolved = NSRunningApplication(processIdentifier: ownerPID)?.bundleIdentifier ?? ""
                bundleCache[ownerPID] = resolved
                bundleID = resolved
            }

            result.append(WindowInfo(
                windowID: windowNum,
                pid: ownerPID,
                app: ownerName,
                bundleID: bundleID,
                title: title,
                x: Double(rect.origin.x),
                y: Double(rect.origin.y),
                width: Double(rect.size.width),
                height: Double(rect.size.height),
                isFrontmost: ownerPID == frontmostPID
            ))
        }

        return result
    }

    /// Deterministically selects a window from `windows` using priority:
    /// `window_id` > `pid` > `app` (exact bundleID/name, then bundleID/app substring,
    /// and optionally window title substring) > frontmost window.
    public static func selectWindow(
        from windows: [WindowInfo],
        selector: WindowSelector,
        allowTitleMatch: Bool = true
    ) throws -> WindowInfo {
        if let wid = selector.windowID {
            if let match = windows.first(where: { $0.windowID == wid }) {
                return match
            }
            throw WindowManagerError.windowNotFound("window_id=\(wid)")
        }

        if let pid = selector.pid {
            let matches = windows.filter { $0.pid == pid }
            if let best = matches.max(by: { ($0.width * $0.height) < ($1.width * $1.height) }) {
                return best
            }
            throw WindowManagerError.windowNotFound("pid=\(pid)")
        }

        if let appQuery = selector.app {
            let q = appQuery.lowercased()
            // 1. Exact bundle ID or exact app name match.
            let exact = windows.filter {
                $0.bundleID.lowercased() == q || $0.app.lowercased() == q
            }
            if let best = exact.max(by: { ($0.width * $0.height) < ($1.width * $1.height) }) {
                return best
            }
            // 2. Case-insensitive substring match on bundle ID or app name (prefer this
            // over window title so an IDE editing "elvish-app" doesn't hijack "Elvish").
            let appPartial = windows.filter {
                $0.bundleID.lowercased().contains(q) || $0.app.lowercased().contains(q)
            }
            if let best = appPartial.max(by: { ($0.width * $0.height) < ($1.width * $1.height) }) {
                return best
            }
            // 3. Optional substring match on window title.
            if allowTitleMatch {
                let titlePartial = windows.filter {
                    $0.title.lowercased().contains(q)
                }
                if let best = titlePartial.max(by: { ($0.width * $0.height) < ($1.width * $1.height) }) {
                    return best
                }
            }
            throw WindowManagerError.windowNotFound("app=\(appQuery)")
        }

        if let front = windows.first(where: \.isFrontmost) {
            return front
        }
        if let first = windows.first {
            return first
        }
        throw WindowManagerError.windowNotFound("no visible application windows")
    }

    /// Launches an application by bundle ID (e.g. `com.apple.calculator`) or
    /// display name (e.g. `Calculator`) using `/usr/bin/open` and waits up to
    /// `timeout` seconds for a visible window to appear.
    public static func launchAndWaitForWindow(
        appQuery: String,
        timeout: TimeInterval = 5.0
    ) async throws -> WindowInfo {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        // Bundle IDs contain dots and no spaces (e.g. com.apple.calculator).
        if appQuery.contains(".") && !appQuery.contains(" ") {
            proc.arguments = ["-b", appQuery]
        } else {
            proc.arguments = ["-a", appQuery]
        }
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try proc.run()
        proc.waitUntilExit()

        let selector = WindowSelector(app: appQuery)
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let windows = listWindows()
            if let found = try? selectWindow(from: windows, selector: selector, allowTitleMatch: false) {
                // Allow freshly launched SwiftUI/Flutter/WebKit windows one frame (~350ms)
                // to finish initial layout and populate their Accessibility subtree.
                try? await Task.sleep(for: .milliseconds(350))
                return listWindows().first(where: { $0.windowID == found.windowID }) ?? found
            }
            try await Task.sleep(for: .milliseconds(200))
        }
        throw WindowManagerError.windowNotFound("app=\(appQuery) (launched but no visible window appeared within \(Int(timeout))s)")
    }

    /// Activates the target process and raises its window reliably across macOS
    /// 14+ cooperative-activation boundaries using AXFrontmost + AXRaise.
    @discardableResult
    public static func activateProcess(pid: Int32, windowTitle: String = "") async throws -> Bool {
        guard let running = NSRunningApplication(processIdentifier: pid), !running.isTerminated else {
            throw WindowManagerError.processExited(pid)
        }

        // 1. Raise via Accessibility (works from CLI/LSUIElement helpers when
        //    NSRunningApplication.activate() is ignored by macOS 14+ cooperative activation).
        if AXIsProcessTrusted() {
            let appElement = AXUIElementCreateApplication(pid)
            AXUIElementSetAttributeValue(appElement, kAXFrontmostAttribute as CFString, kCFBooleanTrue)

            var windowsRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute as CFString, &windowsRef) == .success,
               let axWindows = windowsRef as? [AXUIElement], !axWindows.isEmpty {
                let targetWin: AXUIElement
                if !windowTitle.isEmpty,
                   let match = axWindows.first(where: { win in
                       var titleRef: CFTypeRef?
                       return AXUIElementCopyAttributeValue(win, kAXTitleAttribute as CFString, &titleRef) == .success
                           && (titleRef as? String) == windowTitle
                   }) {
                    targetWin = match
                } else {
                    targetWin = axWindows[0]
                }
                AXUIElementSetAttributeValue(targetWin, kAXMainAttribute as CFString, kCFBooleanTrue)
                AXUIElementPerformAction(targetWin, kAXRaiseAction as CFString)
            }
        }

        // 2. Also request standard AppKit activation.
        _ = running.activate(options: [.activateAllWindows])

        // 3. Wait briefly until WindowServer confirms the target PID is frontmost.
        let deadline = Date().addingTimeInterval(0.4)
        while Date() < deadline {
            if NSWorkspace.shared.frontmostApplication?.processIdentifier == pid {
                return true
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        return running.isActive
    }
}
