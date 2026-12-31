// Copyright 2026 Google LLC
// Licensed under the Apache License, Version 2.0

@preconcurrency import AVFoundation
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
@preconcurrency import ScreenCaptureKit

public struct RecordingResult: Sendable, Codable, Equatable {
    public let ok: Bool
    public let outputPath: String
    public let windowID: UInt32
    public let app: String
    public let width: Int
    public let height: Int
    public let frames: Int
    public let dropped: Int

    enum CodingKeys: String, CodingKey {
        case ok
        case outputPath = "output_path"
        case windowID = "window_id"
        case app
        case width
        case height
        case frames
        case dropped
    }

    public init(
        ok: Bool,
        outputPath: String,
        windowID: UInt32,
        app: String,
        width: Int,
        height: Int,
        frames: Int,
        dropped: Int
    ) {
        self.ok = ok
        self.outputPath = outputPath
        self.windowID = windowID
        self.app = app
        self.width = width
        self.height = height
        self.frames = frames
        self.dropped = dropped
    }
}

public enum ScreenRecorderError: Error, LocalizedError, Sendable {
    case permissionDenied
    case missingOutputPath
    case windowUnavailable(UInt32)
    case writerSetupFailed(String)

    public var errorDescription: String? {
        switch self {
        case .permissionDenied:
            return "Screen Recording permission is not granted. Enable it in System Settings -> Privacy & Security -> Screen & System Audio Recording."
        case .missingOutputPath:
            return "output_path is required for start_recording"
        case .windowUnavailable(let wid):
            return "ScreenCaptureKit could not find window_id=\(wid) for recording"
        case .writerSetupFailed(let detail):
            return "AVAssetWriter setup failed: \(detail)"
        }
    }
}

/// Hardware-accelerated macOS desktop window video recorder backed by
/// `ScreenCaptureKit` (`SCStream`) + `AVAssetWriter` (H.264 MP4 with `faststart`),
/// writing at even logical point dimensions without requiring external `ffmpeg`.
public final class WindowVideoRecorder: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    public let window: WindowInfo
    public let outputURL: URL
    public let width: Int
    public let height: Int
    public let fps: Int

    private let videoQueue = DispatchQueue(label: "com.ghchinoy.riptide-macos-driver.screen-recorder")
    private let writer: AVAssetWriter
    private let writerInput: AVAssetWriterInput
    private var stream: SCStream?

    private var sessionStarted = false
    private var stopped = false
    private var frameCount = 0
    private var droppedCount = 0
    private var lastError: String?

    public init(window: WindowInfo, outputPath: String, fps: Int = 10) throws {
        let trimmed = outputPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw ScreenRecorderError.missingOutputPath
        }

        let url = URL(fileURLWithPath: trimmed).standardizedFileURL
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }

        // H.264 requires even pixel dimensions.
        let evenW = max(Int(window.width.rounded()) & ~1, 2)
        let evenH = max(Int(window.height.rounded()) & ~1, 2)

        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        writer.shouldOptimizeForNetworkUse = true

        let bitrate = max(evenW * evenH * 3, 1_000_000)
        let videoSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: evenW,
            AVVideoHeightKey: evenH,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: bitrate,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
            ],
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        input.expectsMediaDataInRealTime = true

        guard writer.canAdd(input) else {
            throw ScreenRecorderError.writerSetupFailed("cannot add video input to AVAssetWriter")
        }
        writer.add(input)

        self.window = window
        self.outputURL = url
        self.width = evenW
        self.height = evenH
        self.fps = min(max(fps, 1), 30)
        self.writer = writer
        self.writerInput = input
        super.init()
    }

    public func start() async throws {
        guard CGPreflightScreenCaptureAccess() else {
            throw ScreenRecorderError.permissionDenied
        }

        let content = try await SCShareableContent.excludingDesktopWindows(
            false,
            onScreenWindowsOnly: true
        )
        guard let scWindow = content.windows.first(where: { $0.windowID == window.windowID }) else {
            throw ScreenRecorderError.windowUnavailable(window.windowID)
        }

        let filter = SCContentFilter(desktopIndependentWindow: scWindow)
        let config = SCStreamConfiguration()
        config.width = width
        config.height = height
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(fps))
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.scalesToFit = true
        config.showsCursor = true
        config.queueDepth = 4

        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: videoQueue)
        self.stream = stream
        try await stream.startCapture()
    }

    public func stop() async throws -> RecordingResult {
        if let activeStream = stream {
            stream = nil
            try? await activeStream.stopCapture()
        }

        let summary: (frames: Int, dropped: Int, err: String?) = await withCheckedContinuation { cont in
            videoQueue.async {
                if self.stopped {
                    cont.resume(returning: (self.frameCount, self.droppedCount, self.lastError))
                    return
                }
                self.stopped = true

                if !self.sessionStarted || self.frameCount == 0 {
                    self.writer.cancelWriting()
                    try? FileManager.default.removeItem(at: self.outputURL)
                    cont.resume(returning: (self.frameCount, self.droppedCount, self.lastError))
                    return
                }

                self.writerInput.markAsFinished()
                self.writer.finishWriting {
                    let errMsg = self.writer.error?.localizedDescription ?? self.lastError
                    cont.resume(returning: (self.frameCount, self.droppedCount, errMsg))
                }
            }
        }

        if let errMsg = summary.err, summary.frames == 0 {
            throw ScreenRecorderError.writerSetupFailed(errMsg)
        }

        return RecordingResult(
            ok: true,
            outputPath: outputURL.path,
            windowID: window.windowID,
            app: window.app,
            width: width,
            height: height,
            frames: summary.frames,
            dropped: summary.dropped
        )
    }

    public func stream(
        _ stream: SCStream,
        didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
        of outputType: SCStreamOutputType
    ) {
        guard outputType == .screen, !stopped, CMSampleBufferDataIsReady(sampleBuffer) else {
            return
        }
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(
            sampleBuffer,
            createIfNecessary: false
        ) as? [[SCStreamFrameInfo: Any]],
              let first = attachments.first,
              let statusRaw = first[.status] as? Int,
              let status = SCFrameStatus(rawValue: statusRaw),
              status == .complete else {
            return
        }

        if !sessionStarted {
            guard writer.startWriting() else {
                lastError = writer.error?.localizedDescription ?? "startWriting failed"
                return
            }
            let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            writer.startSession(atSourceTime: pts)
            sessionStarted = true
        }

        guard writer.status == .writing, writerInput.isReadyForMoreMediaData else {
            droppedCount += 1
            return
        }
        if writerInput.append(sampleBuffer) {
            frameCount += 1
        } else {
            droppedCount += 1
            if let err = writer.error {
                lastError = err.localizedDescription
            }
        }
    }

    public func stream(_ stream: SCStream, didStopWithError error: Error) {
        videoQueue.async {
            self.lastError = error.localizedDescription
        }
    }
}
