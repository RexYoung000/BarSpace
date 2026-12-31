import AppKit
import ScreenCaptureKit
import VideoToolbox
import os

// The output queue is serial. Consume a single complete frame, without audio or a recording output.
final class ScreenshotFrameReader: NSObject, SCStreamOutput, SCStreamDelegate {
    private typealias Session = ScreenshotStreamSession<CGImage>
    private let deadline = ContinuousClock.now + .seconds(3)
    private let pipe = AsyncStream<Session.Event>.makeStream()
    private let accepting = OSAllocatedUnfairLock(initialState: true)
    private let queue = DispatchQueue(label: "BarSpace.screenshot", qos: .userInitiated)

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        accepting.withLock { $0 = false }
        pipe.continuation.yield(.ended(error))
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, ContinuousClock.now < deadline, accepting.withLock({ $0 }), sampleBuffer.isValid,
            let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]],
            let raw = attachments.first?[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete,
            let buffer = sampleBuffer.imageBuffer else { return }
        let sink = pipe.continuation
        guard accepting.withLock({ open in
            guard open else { return false }
            open = false
            sink.yield(.completeFrame)
            return true
        }) else { return }
        var cg: CGImage?
        guard VTCreateCGImageFromCVPixelBuffer(buffer, options: nil, imageOut: &cg) == noErr, let cg else {
            sink.yield(.converted(.failure(ShotFailure.failed)))
            return
        }
        sink.yield(.converted(.success(cg)))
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

    // Report a stalled capture without letting the caller release its update guard.
    @MainActor static func capture(
        filter: SCContentFilter, configuration: SCStreamConfiguration,
        onTimeout: @escaping @MainActor @Sendable () -> Void = {}
    ) async throws -> CGImage {
        try Task.checkCancellation()
        let receiver = ScreenshotFrameReader()
        configuration.queueDepth = 3
        configuration.capturesAudio = false
        configuration.pixelFormat = kCVPixelFormatType_32BGRA
        let stream = SCStream(filter: filter, configuration: configuration, delegate: receiver)
        try stream.addStreamOutput(receiver, type: .screen, sampleHandlerQueue: receiver.queue)
        let (events, sink) = receiver.pipe
        let accepting = receiver.accepting
        let deadline = receiver.deadline
        let timeout = Task.detached {
            try await Task.sleep(until: deadline, clock: .continuous)
            accepting.withLock { $0 = false }
            sink.yield(.abort(ShotFailure.timedOut))
            await MainActor.run {
                if !Task.isCancelled { onTimeout() }
            }
        }
        defer {
            timeout.cancel()
            accepting.withLock { $0 = false }
            sink.finish()
            withExtendedLifetime(receiver) {}
        }
        let image = try await Session.read(events) {
            guard ContinuousClock.now < deadline else { throw ShotFailure.timedOut }
            stream.startCapture { @Sendable error in
                if error != nil { accepting.withLock { $0 = false } }
                sink.yield(.started(error))
            }
        } stop: { id in
            accepting.withLock { $0 = false }
            stream.stopCapture { @Sendable error in sink.yield(.stopped(id, error)) }
        } cancel: {
            timeout.cancel()
            accepting.withLock { $0 = false }
            sink.yield(.abort(CancellationError()))
        }
        guard ContinuousClock.now < deadline else { throw ShotFailure.timedOut }
        return image
    }
}

// One instance per compatibility request. Closing the frame is independent
// of releasing the caller's update guard. No SDK objects live in this state.
struct ScreenshotStreamSession<Frame: Sendable> {
    typealias Outcome = Result<Frame, Error>
    enum Event: Sendable {
        case started(Error?), completeFrame, converted(Outcome), abort(Error), ended(Error), stopped(Int, Error?)
    }
    enum Action {
        case wait, stop(Int), finish(Outcome)
    }

    private enum FrameState { case waiting, converting, converted }
    private enum StopState { case idle, pending, confirmed, ended }

    private var starting = true
    private var frame = FrameState.waiting
    private var outcome: Outcome?
    private var attempts = 0
    private var stopState = StopState.idle
    private var finished = false

    private mutating func fail(_ error: Error) {
        if case .failure = outcome { return }
        outcome = .failure(error)
    }

    // A stop requested before any evidence of startup can complete out of
    // order. Only the delegate's terminal notification survives a late start.
    private mutating func observedStart() {
        if stopState != .ended { stopState = .idle }
    }

    mutating func receive(_ event: Event) -> Action {
        guard !finished else { return .wait }
        switch event {
        case .started(let error):
            guard starting else { return .wait }
            starting = false
            if let error {
                fail(error)
                if frame == .waiting { stopState = .confirmed }
            } else if frame == .waiting {
                observedStart()
            }
        case .completeFrame:
            guard frame == .waiting, stopState != .ended else { return .wait }
            // Output proves the stream was live even if conversion fails or
            // cancellation wins. Ask for a stop without waiting for conversion.
            frame = .converting
            if starting { observedStart() }
        case .converted(let result):
            guard frame == .converting else { return .wait }
            frame = .converted
            // A failure can discard the image, but cannot complete its conversion.
            if outcome == nil { outcome = result }
        case .abort(let error):
            fail(error)
        case .ended(let error):
            fail(error)
            stopState = .ended
        case .stopped(let id, let error):
            guard stopState == .pending, id == attempts else { return .wait }
            if let error {
                stopState = .idle
                fail(error)
            } else {
                stopState = .confirmed
            }
        }
        guard frame != .waiting || outcome != nil else { return .wait }
        if stopState == .confirmed || stopState == .ended, !starting, frame != .converting, let outcome {
            finished = true
            self.outcome = nil
            return .finish(outcome)
        }
        // At most one retry, never another start. After two unsuccessful
        // stops only the system's terminal delegate callback can release us.
        guard stopState == .idle, attempts < 2, !starting || attempts == 0 else { return .wait }
        attempts += 1
        stopState = .pending
        return .stop(attempts)
    }

    @MainActor static func read(
        _ events: AsyncStream<Event>, start: () throws -> Void, stop: @escaping @MainActor (Int) -> Void,
        cancel: @Sendable () -> Void
    ) async throws -> Frame {
        let result = try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try start()
            // Cancellation of the controller must not end this iteration.
            // The caller owns the continuation until this task returns.
            let cleanup = Task { @MainActor () -> Outcome in
                var session = Self()
                for await event in events {
                    switch session.receive(event) {
                    case .wait: continue
                    case .stop(let id): stop(id)
                    case .finish(let outcome): return outcome
                    }
                }
                return .failure(CancellationError())
            }
            return await cleanup.value
        } onCancel: {
            cancel()
        }
        try Task.checkCancellation()
        return try result.get()
    }
}
