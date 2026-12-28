#if DEBUG
import AppKit
import BarSpaceCore
import BarSpaceSystem

private final class TestPointer: @unchecked Sendable {
    private let lock = NSLock()
    private var history: [Bool] = []
    func setHidden(_ hidden: Bool) { lock.withLock { history.append(hidden) } }
    var events: [Bool] { lock.withLock { history } }
}

/// Exercise the worker's real run loop, interrupt logic and asynchronous release
/// confirmation. This path uses the explicit process-only initializer exclusively.
@MainActor final class LocalWorkerTest {
    struct Failure: Error, LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    private var remaining: Int?
    private var held: Double = 0
    private var end: WipeSession.Exit?
    private var completions = 0
    private var staleProgress = 0
    private var releasedAtCompletion = false
    private let id = getpid()
    private var driver: WipeDriver?
    private var pointer = TestPointer()
    private var startTime: TimeInterval = 0
    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    static func run() async throws {
        try await LocalWorkerTest().exercise()
    }
    private func require(_ value: Bool, _ message: String) throws {
        if !value {
            FileHandle.standardError.write(Data("进程内驱动检查 · \(message)\n".utf8))
            throw Failure(message: message)
        }
    }

    private func filters() -> [CGEventTapInformation]? {
        var list = Array(repeating: CGEventTapInformation(), count: 512)
        var n: UInt32 = 0
        guard CGGetEventTapList(512, &list, &n) == .success, n <= 512 else { return nil }
        return list.prefix(Int(n)).filter { $0.tappingProcess == id && $0.enabled && $0.options == .defaultTap }
    }

    private func start(_ duration: WipeDuration = .minute) async throws {
        try require(id == getpid() && id > 1 && filters()?.isEmpty == true, "上次过滤尚未释放")
        remaining = nil
        held = 0
        end = nil
        completions = 0
        staleProgress = 0
        releasedAtCompletion = false
        let probe = TestPointer()
        pointer = probe
        let cursor = WipeCursor { probe.setHidden($0) }
        let engine = WipeDriver(checkingThisProcess: duration, cursor: cursor) { [weak self] update in
            guard let self else { return }
            switch update {
            case .progress(let seconds, let pressedAt, _):
                if end != nil { staleProgress += 1 }
                cursor.coverDidAppear()
                remaining = seconds
                held = WipeSession.holdFraction(pressedAt: pressedAt, now: now)
            case .finished(let reason):
                cursor.restore()
                completions += 1
                end = reason
                releasedAtCompletion = filters()?.isEmpty == true
            }
        }
        driver = engine
        startTime = now
        engine.start()
        engine.start() // Repeated starts must still create just one local filter.
        try await wait(3) { remaining != nil || end != nil }
        try require(end == nil, "本机未能启用测试进程专用驱动")
        try require(remaining == duration.rawValue, "初始时间错误")
        let active = filters() ?? []
        try require(active.count == 1 && active[0].processBeingTapped == id, "不是唯一的进程内过滤")
        try require(WipeEventFilter.complete(mask: active[0].eventsOfInterest), "掩码不完整")
    }

    private func wait(_ limit: TimeInterval, until predicate: () -> Bool) async throws {
        let deadline = now + limit
        while !predicate() && now < deadline { try await Task.sleep(for: .milliseconds(15)) }
        try require(predicate(), "等待状态超时")
    }

    private func sendEscape(_ down: Bool) throws {
        guard id == getpid(), let active = filters(), active.count == 1, active[0].processBeingTapped == id,
              let event = CGEvent(keyboardEventSource: nil, virtualKey: 53, keyDown: down) else {
            throw Failure(message: "进程范围未确认")
        }
        event.postToPid(id)
    }

    private func checkEnd(_ expected: WipeSession.Exit, timeout: TimeInterval = 3) async throws {
        try await wait(timeout) { end != nil }
        if let problem = driver?.interruption {
            print(String(format: "诊断 · %@ · %.3f 秒", problem.explanation, now - startTime))
        }
        try require(end == expected, "结束原因错误 · \(String(describing: end))")
        try require(completions == 1 && staleProgress == 0, "完成次数或迟到进度不正确")
        try require(releasedAtCompletion && filters()?.isEmpty == true, "完成回调早于事件源释放")
        try require(pointer.events == [true, false], "指针替身隐藏和恢复没有准确配对")
        print(String(format: "PASS 进程内驱动 · %@ · %.3f 秒 · 回调时过滤已解除", String(describing: expected), now - startTime))
        driver = nil
    }

    private func simulateUnresponsiveUI() throws {
        try require(pointer.events == [true], "遮罩替身尚未请求临时隐藏")
        let until = now + 2.05
        // Intentionally stall only this test's UI thread while the driver is alive.
        // A safe worker releases its tap before the first UI callback can run again.
        Thread.sleep(forTimeInterval: max(0, until - now))
        try require(filters()?.isEmpty == true, "界面不响应时驱动没有自行释放")
        try require(completions == 0 && pointer.events == [true, false], "主线程卡住时指针恢复依赖主线程")
        print("PASS 界面仍被阻塞 · 完成回调未执行 · 指针替身已由工作线程恢复")
    }

    private func exercise() async throws {
        defer { driver?.end(.quit) }
        try await start()
        try sendEscape(true)
        try await wait(1) { held > 0.03 }
        try sendEscape(false)
        try await wait(1) { held == 0 }
        let down = now
        try sendEscape(true)
        try await checkEnd(.escape, timeout: 5)
        try require(now - down >= 3, "Esc 在连续 3 秒前结束")
        for reason: WipeSession.Exit in [.interrupted, .sleep, .quit] {
            try await start()
            driver?.end(reason)
            driver?.end(.elapsed)
            try await checkEnd(reason)
        }
        try await start()
        try simulateUnresponsiveUI()
        try await checkEnd(.interrupted)
        if CommandLine.arguments.contains("--duration") {
            for duration in WipeDuration.allCases {
                try await start(duration)
                try await checkEnd(.elapsed, timeout: TimeInterval(duration.rawValue) + 4)
                try require(now - startTime >= TimeInterval(duration.rawValue), "到期前提前停止")
            }
        }
    }
}
#endif
