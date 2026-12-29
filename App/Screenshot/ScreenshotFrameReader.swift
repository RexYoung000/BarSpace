import AppKit
import ScreenCaptureKit
import VideoToolbox

// The output queue is serial. Consume a single complete frame, without audio or a recording output.
final class ScreenshotFrameReader: NSObject, SCStreamOutput, SCStreamDelegate {
    private let result = AsyncThrowingStream<CGImage, Error>.makeStream(bufferingPolicy: .bufferingOldest(1))
    private var delivered = false
    private let queue = DispatchQueue(label: "BarSpace.screenshot", qos: .userInitiated)

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        result.continuation.finish(throwing: error)
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, !delivered, sampleBuffer.isValid,
            let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]],
            let raw = attachments.first?[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete,
            let buffer = sampleBuffer.imageBuffer else { return }
        delivered = true
        var cg: CGImage?
        guard VTCreateCGImageFromCVPixelBuffer(buffer, options: nil, imageOut: &cg) == noErr, let cg else {
            result.continuation.finish(throwing: ShotFailure.failed)
            return
        }
        result.continuation.yield(cg)
        result.continuation.finish()
    }

    // The system may complete with neither an image nor an error on timeout.
    // The async SDK overlay force-unwraps that result. Keep the optional callback.
    @MainActor static func singleFrame(
        timeout: Duration = .milliseconds(1500),
        request: (@escaping @Sendable (CGImage?, Error?) -> Void) -> Void
    ) async throws -> CGImage {
        try Task.checkCancellation()
        let (frames, response) = AsyncThrowingStream<CGImage, Error>.makeStream(
            bufferingPolicy: .bufferingOldest(1))
        let deadline = Task {
            try await Task.sleep(for: timeout)
            response.finish(throwing: ShotFailure.timedOut)
        }
        defer {
            deadline.cancel()
            response.finish()
        }
        request { image, error in
            if let error {
                response.finish(throwing: error)
            } else if let image {
                response.yield(image)
                response.finish()
            } else {
                response.finish(throwing: ShotFailure.timedOut)
            }
        }
        for try await image in frames {
            try Task.checkCancellation()
            return image
        }
        try Task.checkCancellation()
        throw ShotFailure.failed
    }

    @MainActor static func capture(filter: SCContentFilter, configuration: SCStreamConfiguration) async throws -> CGImage {
        let receiver = ScreenshotFrameReader()
        configuration.queueDepth = 3
        configuration.capturesAudio = false
        configuration.pixelFormat = kCVPixelFormatType_32BGRA
        let stream = SCStream(filter: filter, configuration: configuration, delegate: receiver)
        try stream.addStreamOutput(receiver, type: .screen, sampleHandlerQueue: receiver.queue)
        let pipe = receiver.result
        try Task.checkCancellation()
        try await stream.startCapture()
        let timeout = Task {
            try await Task.sleep(for: .seconds(3))
            pipe.continuation.finish(throwing: ShotFailure.failed)
        }
        defer {
            timeout.cancel()
            pipe.continuation.finish()
            stream.stopCapture { _ in }
        }
        for try await frame in pipe.stream {
            try Task.checkCancellation()
            return frame
        }
        try Task.checkCancellation()
        throw ShotFailure.failed
    }
}
