// Copyright 2026 Google LLC
// Licensed under the Apache License, Version 2.0

import ApplicationServices
import CoreGraphics
import Foundation

public struct PermissionsReport: Sendable, Codable, Equatable {
    public let accessibility: Bool
    public let postEvent: Bool
    public let screenRecording: Bool
    public let ready: Bool
    public let guidance: [String]

    enum CodingKeys: String, CodingKey {
        case accessibility
        case postEvent = "post_event"
        case screenRecording = "screen_recording"
        case ready
        case guidance
    }

    public init(accessibility: Bool, postEvent: Bool, screenRecording: Bool, guidance: [String]) {
        self.accessibility = accessibility
        self.postEvent = postEvent
        self.screenRecording = screenRecording
        self.ready = accessibility && postEvent && screenRecording
        self.guidance = guidance
    }
}

public enum PermissionsChecker {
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

        var guidance: [String] = []
        if !axGranted || !postEventGranted {
            guidance.append("Grant Accessibility (Post Event) access in System Settings -> Privacy & Security -> Accessibility for the terminal running riptide (e.g. /Applications/Rex.app) and/or RiptideMacOSDriver.app, then restart the terminal if macOS cached an older grant.")
        }
        if !screenGranted {
            guidance.append("Grant Screen & System Audio Recording access in System Settings -> Privacy & Security -> Screen & System Audio Recording, then restart the driver.")
        }

        return PermissionsReport(
            accessibility: axGranted,
            postEvent: postEventGranted,
            screenRecording: screenGranted,
            guidance: guidance
        )
    }
}
