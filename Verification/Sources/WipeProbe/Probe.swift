import AppKit
import ApplicationServices
import BarSpaceCore
import BarSpaceSystem

/// Process-local verification. All taps and all events are restricted to this process.
/// Deliberately has no PID argument, no production session path and no overlay.
private final class LocalState {
    static let marker: Int64 = 0x4253_5445_5354
    var session: WipeSession?
    var blocked = 0
    var received = 0
    var passed = 0
    var lost = false
    var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    func filter(_ event: CGEvent, _ type: CGEventType) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            lost = true
            return false
        }
        guard event.getIntegerValueField(.eventSourceUserData) == Self.marker else { return false }
        received += 1
        guard var current = session else { passed += 1; return false }
        let stop = WipeEventFilter.consume(type, event, now: now, in: &current)
        session = current
        if stop { blocked += 1 } else { passed += 1 }
        return stop
    }
}

@main private struct App {
    struct Failure: Error { let reason: String }
    static func check(_ value: Bool, _ message: String) throws {
        guard value else { throw Failure(reason: message) }
    }

    @MainActor static func main() async {
        do {
            let app = NSApplication.shared
            app.setActivationPolicy(.prohibited)
            let access = WipePermissions.current()
            print("进程内测试预检 · 辅助功能 \(access.accessibility) · 输入监控 \(access.input) · 安全输入 \(access.secureInput)")
            if CommandLine.arguments.contains("--preflight") { return }
            try check(access.ready, access.explanation + "不会请求新权限。")
            #if DEBUG
            if CommandLine.arguments.contains("--worker") {
                try await LocalWorkerTest.run()
                return
            }
            #endif
            let state = LocalState()
            try run(state)
            print("PASS 仅本进程 · \(state.received) 个测试事件，\(state.blocked) 个被过滤，\(state.passed) 个通过")
        } catch {
            let message = (error as? Failure)?.reason ?? "系统调用失败"
            FileHandle.standardError.write(Data(("核对失败 · " + message + "\n").utf8))
            exit(1)
        }
    }

    @MainActor private static func run(_ state: LocalState) throws {
        let ownProcess = getpid()
        try check(ownProcess > 1, "缺少本进程身份")
        let context = Unmanaged.passUnretained(state).toOpaque()
        guard let tap = CGEvent.tapCreateForPid(pid: ownProcess, place: .headInsertEventTap, options: .defaultTap,
                eventsOfInterest: WipeEventFilter.requested, callback: { _, type, event, raw in
                    guard let raw else { return Unmanaged.passUnretained(event) }
                    let state = Unmanaged<LocalState>.fromOpaque(raw).takeUnretainedValue()
                    return state.filter(event, type) ? nil : Unmanaged.passUnretained(event)
                }, userInfo: context) else { throw Failure(reason: "无法建立仅本进程的事件过滤") }
        defer { CGEvent.tapEnable(tap: tap, enable: false); CFMachPortInvalidate(tap) }
        guard let source = CFMachPortCreateRunLoopSource(nil, tap, 0) else { throw Failure(reason: "缺少事件源") }
        let loop = CFRunLoopGetCurrent()
        CFRunLoopAddSource(loop, source, .defaultMode)
        defer { CFRunLoopRemoveSource(loop, source, .defaultMode) }
        CGEvent.tapEnable(tap: tap, enable: true)
        var info = Array(repeating: CGEventTapInformation(), count: 256)
        var count: UInt32 = 0
        try check(CGGetEventTapList(256, &info, &count) == .success, "无法核实过滤范围")
        let mine = info.prefix(Int(count)).filter { $0.tappingProcess == ownProcess && $0.enabled }
        try check(!mine.isEmpty && mine.allSatisfy { $0.processBeingTapped == ownProcess },
                  "未确认仅限本进程，不继续测试")
        guard let capture = mine.first(where: { WipeEventFilter.complete(mask: $0.eventsOfInterest) }) else {
            throw Failure(reason: "本进程未获完整键盘及指针掩码")
        }
        print("PASS 仅本进程 · 必需掩码完整 · 申请的附加掩码均有返回 \(capture.eventsOfInterest & WipeEventFilter.requested == WipeEventFilter.requested)")
        let absent = (0..<64).filter { bit in
            let mask = CGEventMask(1) << bit
            return WipeEventFilter.requested & mask != 0 && capture.eventsOfInterest & mask == 0
        }
        print("本进程未返回的附加事件类型 \(absent)")
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 240, height: 120),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.ignoresMouseEvents = true
        defer { window.close() }

        func send(_ event: CGEvent?, blocked: Bool) throws {
            guard let event, getpid() == ownProcess else { throw Failure(reason: "无法构造本进程测试事件") }
            let before = state.received, total = state.blocked
            event.setIntegerValueField(.eventSourceUserData, value: LocalState.marker)
            event.postToPid(ownProcess)
            let until = state.now + 1
            while state.now < until && state.received == before { CFRunLoopRunInMode(.defaultMode, 0.02, true) }
            try check(!state.lost && state.received == before + 1, "测试事件未到达本进程回调")
            try check(state.blocked == total + (blocked ? 1 : 0), "过滤结果不符合约定")
        }
        func press(_ key: CGKeyCode, down: Bool = true, blocked: Bool = true) throws {
            try send(CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: down), blocked: blocked)
        }
        func keepRunning(_ seconds: TimeInterval) {
            let end = state.now + seconds
            while state.now < end, !state.lost {
                CFRunLoopRunInMode(.defaultMode, 0.02, false)
                state.session?.tick(ProcessInfo.processInfo.systemUptime)
            }
        }

        try press(0, blocked: false)
        try press(0, down: false, blocked: false)
        state.session = WipeSession(.minute, now: state.now)
        try press(0)
        try press(0, down: false)
        try send(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: 14,
                         wheel2: 0, wheel3: 0), blocked: true)
        for kind: CGEventType in [.mouseMoved, .leftMouseDown, .leftMouseDragged, .leftMouseUp] {
            try send(CGEvent(mouseEventSource: nil, mouseType: kind, mouseCursorPosition: CGPoint(x: 11, y: 20),
                             mouseButton: .left), blocked: true)
        }
        try press(53)
        keepRunning(0.15)
        try press(53, down: false)
        try check(state.session?.active == true && state.session?.pressedAt == nil, "短按不应退出")
        try press(53)
        keepRunning(2.65)
        try check(state.session?.active == true, "未满 3 秒提前退出")
        keepRunning(0.5)
        try check(state.session?.exit == .escape, "连续长按应退出")
        try press(53, down: false, blocked: false)
        try press(0, blocked: false)
        try press(0, down: false, blocked: false)
        print("PASS 本进程短按、连续长按 3 秒、后续事件恢复")
        if CommandLine.arguments.contains("--duration") {
            for duration in WipeDuration.allCases {
                state.session = WipeSession(duration, now: state.now)
                try press(0)
                try press(0, down: false)
                keepRunning(Double(duration.rawValue) + 0.16)
                try check(state.session?.exit == .elapsed, "时长结束后没有恢复")
                try press(0, blocked: false)
                try press(0, down: false, blocked: false)
                print("PASS 本进程 \(duration.rawValue) 秒实际计时恢复")
            }
        }
    }
}
