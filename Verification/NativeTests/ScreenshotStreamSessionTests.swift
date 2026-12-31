import Testing

@Suite("截图兼容流的启停与交接")
@MainActor struct ScreenshotStreamSessionTests {
    private typealias Session = ScreenshotStreamSession<Int>
    private enum Fault: Error { case timeout, cancelled, start, conversion, system, stop }
    private enum Step: Equatable {
        case wait, stop(Int), delivered(Int), rejected(Fault?)
    }

    // Only a finish can release the controller's job. Frames are integer tokens.
    private func trace(_ events: [Session.Event]) -> [Step] {
        var session = Session()
        return events.map { event in
            switch session.receive(event) {
            case .wait: .wait
            case .stop(let id): .stop(id)
            case .finish(.success(let frame)): .delivered(frame)
            case .finish(.failure(let error)): .rejected(error as? Fault)
            }
        }
    }

    @Test func lateStartCannotUndoTimeoutOrUseAnEarlierStop() {
        for error in [nil, Fault.stop] {
            let steps = trace([
                .abort(Fault.timeout), .stopped(1, error), .started(nil), .completeFrame,
                .converted(.success(9)), .stopped(1, nil), .stopped(2, nil), .started(nil),
            ])
            #expect(steps == [.stop(1), .wait, .stop(2), .wait, .wait, .wait, .rejected(.timeout), .wait])
        }
        let delayed = trace([.abort(Fault.timeout), .started(nil), .stopped(1, nil), .stopped(2, nil)])
        #expect(delayed == [.stop(1), .stop(2), .wait, .rejected(.timeout)])
        #expect(trace([.started(Fault.start), .completeFrame]) == [.rejected(.start), .wait])
        #expect(trace([.started(nil), .abort(Fault.timeout), .stopped(1, nil)]) ==
            [.wait, .stop(1), .rejected(.timeout)])
    }

    @Test func onlyFirstCompleteFrameSurvivesBothAcknowledgements() {
        let first = Session.Event.converted(.success(1))
        #expect(trace([.started(nil), .completeFrame, first, .completeFrame, .converted(.success(2)),
                       .stopped(1, nil), .ended(Fault.system)]) ==
            [.wait, .stop(1), .wait, .wait, .wait, .delivered(1), .wait])
        #expect(trace([.completeFrame, .stopped(1, nil), .started(nil), first]) ==
            [.stop(1), .wait, .wait, .delivered(1)])
        #expect(trace([.started(nil), .completeFrame, first, .abort(Fault.cancelled), .stopped(1, nil)]) ==
            [.wait, .stop(1), .wait, .wait, .rejected(.cancelled)])
    }

    @Test func cancelledConversionStillProvesThereWasOutput() {
        let steps = trace([.completeFrame, .abort(Fault.timeout), .converted(.success(3)),
                           .started(Fault.start), .stopped(1, nil)])
        #expect(steps == [.stop(1), .wait, .wait, .wait, .rejected(.timeout)])
        #expect(trace([.started(nil), .completeFrame, .converted(.failure(Fault.conversion)), .stopped(1, nil)]) ==
            [.wait, .stop(1), .wait, .rejected(.conversion)])
    }

    @Test func stopFailureDoesNotReleaseTheJobOrAdmitStaleReplies() {
        let steps = trace([
            .started(nil), .completeFrame, .converted(.success(1)), .stopped(1, Fault.stop), .stopped(1, nil),
            .stopped(2, Fault.stop), .abort(Fault.timeout), .completeFrame, .ended(Fault.system),
        ])
        #expect(steps == [.wait, .stop(1), .wait, .stop(2), .wait, .wait, .wait, .wait, .rejected(.stop)])
        #expect(trace([.started(nil), .ended(Fault.system), .completeFrame]) ==
            [.wait, .rejected(.system), .wait])
    }

    @Test func terminalDelegateSurvivesLateStartUnlikeAnEarlyStopTicket() {
        for startError in [nil, Fault.start] {
            #expect(trace([.ended(Fault.system), .started(startError), .stopped(1, Fault.stop),
                           .stopped(2, Fault.stop), .completeFrame]) ==
                [.wait, .rejected(.system), .wait, .wait, .wait])
            for stopError in [nil, Fault.stop] {
                #expect(trace([.abort(Fault.timeout), .ended(Fault.system), .stopped(1, stopError),
                               .started(startError), .ended(Fault.system)]) ==
                    [.stop(1), .wait, .wait, .rejected(.timeout), .wait])
            }
        }
        #expect(trace([.abort(Fault.timeout), .stopped(1, nil), .started(nil), .stopped(2, Fault.stop),
                       .stopped(1, nil), .stopped(2, nil), .ended(Fault.system)]) ==
            [.stop(1), .wait, .stop(2), .wait, .wait, .wait, .rejected(.timeout)])
    }

    @Test func failedCaptureDrainsAcceptedConversionInEveryCompletionOrder() {
        for fault in [Fault.timeout, .cancelled] {
            for result in [Session.Outcome.success(42), .failure(Fault.conversion)] {
                let start = Session.Event.started(nil)
                let stop = Session.Event.stopped(1, nil)
                let converted = Session.Event.converted(result)
                for order in [
                    [start, stop, converted], [start, converted, stop], [stop, start, converted],
                    [stop, converted, start], [converted, start, stop], [converted, stop, start],
                ] {
                    let steps = trace([.completeFrame, .abort(fault)] + order + [.converted(.success(99))])
                    #expect(steps == [.stop(1), .wait, .wait, .wait, .rejected(fault), .wait])
                }
                #expect(trace([start, .completeFrame, .abort(fault), stop, converted]) ==
                    [.wait, .stop(1), .wait, .wait, .rejected(fault)])
            }
            #expect(trace([.started(nil), .completeFrame, .stopped(1, nil), .abort(fault),
                           .converted(.success(42))]) ==
                [.wait, .stop(1), .wait, .wait, .rejected(fault)])
        }
    }

    @Test func otherFailuresAlsoWaitForConversionAndCannotDeliverLateFrames() {
        let converted = Session.Event.converted(.success(7))
        #expect(trace([.completeFrame, .ended(Fault.system), .started(nil), .stopped(1, nil), converted]) ==
            [.stop(1), .wait, .wait, .wait, .rejected(.system)])
        #expect(trace([.completeFrame, .started(Fault.start), .stopped(1, nil), converted]) ==
            [.stop(1), .wait, .wait, .rejected(.start)])
        #expect(trace([.started(nil), .completeFrame, .stopped(1, Fault.stop), .stopped(2, nil), converted]) ==
            [.wait, .stop(1), .stop(2), .wait, .rejected(.stop)])
    }

    @Test func cancellationBeforeEntryDoesNotStartAStream() async {
        let (events, send) = AsyncStream<Session.Event>.makeStream()
        defer { send.finish() }
        let task = Task { @MainActor in
            try await Session.read(events) {
                Issue.record("Started a cancelled request")
                throw Fault.start
            } stop: { _ in Issue.record("Unexpected stop") } cancel: {}
        }
        task.cancel()
        await #expect(throws: CancellationError.self) { _ = try await task.value }
    }

    @Test func cancellingTheCallerStillDrainsTheStopBeforeRetry() async throws {
        let (signals, send) = AsyncStream<Session.Event>.makeStream()
        let (requests, notice) = AsyncStream<Int>.makeStream()
        defer { send.finish(); notice.finish() }
        var busy = true
        let job = Task { @MainActor in
            defer { busy = false; notice.finish() }
            return try await Session.read(signals) {
                notice.yield(0)
            } stop: { id in
                notice.yield(id)
            } cancel: {
                send.yield(.abort(CancellationError()))
            }
        }
        var iterator = requests.makeAsyncIterator()
        try #require(await iterator.next() == 0)
        job.cancel()
        try #require(await iterator.next() == 1)
        #expect(busy)
        send.yield(.stopped(1, Fault.stop))
        send.yield(.started(nil))
        try #require(await iterator.next() == 2)
        #expect(busy)
        send.yield(.stopped(2, nil))
        await #expect(throws: CancellationError.self) { _ = try await job.value }
        #expect(!busy)

        let (next, reply) = AsyncStream<Session.Event>.makeStream()
        defer { reply.finish() }
        let image = try await Session.read(next) {
            send.yield(.completeFrame)
            send.yield(.converted(.success(99)))
            reply.yield(.started(nil))
            reply.yield(.completeFrame)
            reply.yield(.converted(.success(3)))
        } stop: { id in
            reply.yield(.stopped(id, nil))
        } cancel: { Issue.record("Unexpected cancellation") }
        #expect(image == 3)
    }
}
