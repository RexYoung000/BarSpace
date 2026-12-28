import Foundation

/// Keep session ownership until the worker has released its native event source.
/// A queued callback from another run cannot change the current one.
public struct WipeLifecycle: Equatable, Sendable {
    public enum State: Equatable, Sendable {
        case idle, starting(UUID), active(UUID), stopping(UUID)
    }
    public private(set) var state: State = .idle
    public init() {}
    public var busy: Bool { state != .idle }
    public var owner: UUID? {
        switch state {
        case .idle: nil
        case .starting(let id), .active(let id), .stopping(let id): id
        }
    }

    public mutating func begin() -> UUID? {
        guard !busy else { return nil }
        let id = UUID()
        state = .starting(id)
        return id
    }
    public mutating func acceptProgress(_ id: UUID) -> Bool {
        guard state == .starting(id) || state == .active(id) else { return false }
        state = .active(id)
        return true
    }
    public mutating func requestStop() -> Bool {
        guard let owner, state != .stopping(owner) else { return false }
        state = .stopping(owner)
        return true
    }
    public mutating func didRelease(_ id: UUID) -> Bool {
        guard owner == id else { return false }
        state = .idle
        return true
    }
}
