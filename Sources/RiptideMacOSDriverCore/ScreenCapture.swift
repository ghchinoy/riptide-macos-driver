// Copyright 2026 Google LLC
// Licensed under the Apache License, Version 2.0

import CoreGraphics
import Foundation
import ImageIO
@preconcurrency import ScreenCaptureKit
import UniformTypeIdentifiers

public enum ScreenCaptureError: Error, LocalizedError, Sendable {
    case permissionDenied
    case windowUnavailable(UInt32)
    case encodingFailed

    public var errorDescription: String? {
        switch self {
        case .permissionDenied:
            return "Screen Recording permission is not granted. Enable it in System Settings -> Privacy & Security -> Screen & System Audio Recording."
        case .windowUnavailable(let wid):
            return "ScreenCaptureKit could not find window_id=\(wid)"
        case .encodingFailed:
            return "Failed to encode captured CGImage to PNG"
        }
    }
}

public enum ScreenCapture {
    /// Captures a single macOS window as PNG bytes at logical window dimensions
    /// (matching WindowInfo.width x WindowInfo.height so 0..1000 coordinate
    /// denormalization aligns 1:1 without Retina scaling offset).
    public static func captureWindowPNG(window: WindowInfo) async throws -> Data {
        guard CGPreflightScreenCaptureAccess() else {
            throw ScreenCaptureError.permissionDenied
        }

        let content = try await SCShareableContent.excludingDesktopWindows(
            false,
            onScreenWindowsOnly: true
        )
        guard let scWindow = content.windows.first(where: { $0.windowID == window.windowID }) else {
            throw ScreenCaptureError.windowUnavailable(window.windowID)
        }

        let filter = SCContentFilter(desktopIndependentWindow: scWindow)
        let config = SCStreamConfiguration()
        config.width = max(Int(window.width.rounded()), 1)
        config.height = max(Int(window.height.rounded()), 1)
        config.scalesToFit = true
        config.showsCursor = false

        let cgImage = try await SCScreenshotManager.captureImage(
            contentFilter: filter,
            configuration: config
        )
        return try encodePNG(cgImage)
    }

    public static func encodePNG(_ image: CGImage) throws -> Data {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(
            data as CFMutableData,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else {
            throw ScreenCaptureError.encodingFailed
        }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else {
            throw ScreenCaptureError.encodingFailed
        }
        return data as Data
    }
}
