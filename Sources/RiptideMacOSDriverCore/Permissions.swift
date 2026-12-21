// Copyright 2026 Google LLC
// Licensed under the Apache License, Version 2.0

import ApplicationServices
import CoreGraphics
import Foundation

public struct PermissionsReport: Sendable, Codable, Equatable {
    public let accessibility: Bool
    public let screenRecording: Bool
    public let ready: Bool
    public let guidance: [String]

    enum CodingKeys: String, CodingKey {
        case accessibility
        case screenRecording = "screen_recording"
        case ready
        case guidance
    }

    public init(accessibility: Bool, screenRecording: Bool, guidance: [String]) {
        self.accessibility = accessibility
        self.screenRecording = screenRecording
        self.ready = accessibility && screenRecording
        self.guidance = guidance
    }
}

public enum PermissionsChecker {
    /// Checks macOS Accessibility and Screen Recording TCC permissions.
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

        let screenGranted: Bool
        if prompt && !CGPreflightScreenCaptureAccess() {
            screenGranted = CGRequestScreenCaptureAccess()
        } else {
            screenGranted = CGPreflightScreenCaptureAccess()
        }

        var guidance: [String] = []
        if !axGranted {
            guidance.append("Grant Accessibility access in System Settings -> Privacy & Security -> Accessibility for RiptideMacOSDriver (or the terminal running riptide-macos-driver).")
        }
        if !screenGranted {
            guidance.append("Grant Screen & System Audio Recording access in System Settings -> Privacy & Security -> Screen & System Audio Recording, then restart the driver.")
        }

        return PermissionsReport(
            accessibility: axGranted,
            screenRecording: screenGranted,
            guidance: guidance
        )
    }
}
