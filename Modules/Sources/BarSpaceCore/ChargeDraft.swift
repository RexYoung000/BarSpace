import Foundation

/// A drag or a run of arrow-key repeats is one edit. It is isolated from incoming
/// sensor samples and cannot generate two submissions, even if focus also changes.
public struct ChargeDraft: Equatable, Sendable {
    public struct Submission: Equatable, Sendable {
        public let expected: Int
        public let target: Int
    }
    public enum Arrow: Hashable, Sendable {
        case left, right, down, up
        fileprivate var direction: Int {
            switch self {
            case .left, .down: -1
            case .right, .up: 1
            }
        }
    }
    private var pressed = Set<Arrow>()
    public var keyboardActive: Bool { !pressed.isEmpty }
    public private(set) var original: Int?
    public private(set) var options: [Int] = []
    public private(set) var index: Int?
    public var active: Bool { original != nil }
    public var value: Int? { index.flatMap { options.indices.contains($0) ? options[$0] : nil } }
    public init() {}

    public mutating func begin(_ source: ChargeLimitState) {
        guard !active, source.writable, let value = source.value,
              let i = source.supported.firstIndex(of: value) else { return }
        original = value
        options = source.supported
        index = i
    }

    public mutating func move(to position: Double) {
        guard active, position.isFinite, position >= 0, position < Double(options.count) else { return }
        index = min(options.count - 1, Int(position.rounded()))
    }

    public mutating func step(_ direction: Int) {
        guard let index, direction == -1 || direction == 1 else { return }
        move(to: Double(index + direction))
    }

    /// An auto-repeat after Esc or a focus change has no matching key-down.
    /// It cannot start a new edit, even if the slider regains focus.
    public mutating func press(_ arrow: Arrow, repeating: Bool, in state: ChargeLimitState) {
        if repeating {
            guard pressed.contains(arrow) else { return }
        } else {
            guard !active || keyboardActive else { return }
            begin(state)
            guard active, pressed.insert(arrow).inserted else { return }
        }
        step(arrow.direction)
    }

    public mutating func release(_ arrow: Arrow) -> Submission? {
        guard pressed.remove(arrow) != nil, pressed.isEmpty else { return nil }
        return finish()
    }

    public mutating func cancel() { self = Self() }

    public mutating func finish() -> Submission? {
        defer { cancel() }
        guard let original, let value, original != value else { return nil }
        return Submission(expected: original, target: value)
    }
}
