import Foundation

public enum TargetReservationKey: Hashable, Sendable {
    case browser(extensionInstanceId: String, tabId: Int)
    case native(pid: Int32, windowId: UInt32?)

    public func overlaps(_ other: TargetReservationKey) -> Bool {
        switch (self, other) {
        case let (.native(pid, windowId), .native(otherPid, otherWindowId)):
            return pid == otherPid && (windowId == nil || otherWindowId == nil || windowId == otherWindowId)
        default:
            return self == other
        }
    }
}

public struct TargetReservation: Equatable, Sendable {
    public let operationId: String
    public let primaryKey: TargetReservationKey
    public let linkedNativeKey: TargetReservationKey?
    public let taskId: String?
    public let label: String
    public let reservedAt: Date

    public init(
        operationId: String,
        primaryKey: TargetReservationKey,
        linkedNativeKey: TargetReservationKey? = nil,
        taskId: String? = nil,
        label: String,
        reservedAt: Date
    ) {
        self.operationId = operationId
        self.primaryKey = primaryKey
        self.linkedNativeKey = linkedNativeKey
        self.taskId = taskId
        self.label = label
        self.reservedAt = reservedAt
    }

    fileprivate func matches(_ predicate: (TargetReservationKey) -> Bool) -> Bool {
        predicate(primaryKey) || linkedNativeKey.map(predicate) == true
    }
}

public struct TargetReservationConflict: Equatable, Sendable {
    public let operationId: String
    public let taskId: String?
    public let label: String

    public init(operationId: String, taskId: String?, label: String) {
        self.operationId = operationId
        self.taskId = taskId
        self.label = label
    }
}

/// Exclusive even across requests from the same task. Only the owning operation can bypass a reservation.
public final class TargetReservationStore: @unchecked Sendable {
    private let lock = NSLock()
    private var reservations: [String: TargetReservation] = [:]

    public init() {}

    @discardableResult
    public func reserve(_ reservation: TargetReservation) -> TargetReservationConflict? {
        lock.withLock {
            if let existing = reservations.values.first(where: { existing in
                existing.operationId != reservation.operationId && reservation.matches { key in
                    existing.matches(key.overlaps)
                }
            }) {
                return describeConflict(existing)
            }
            reservations[reservation.operationId] = reservation
            return nil
        }
    }

    public func release(operationId: String) {
        lock.withLock {
            _ = reservations.removeValue(forKey: operationId)
        }
    }

    public func releaseAll() {
        lock.withLock { reservations.removeAll() }
    }

    public func conflict(for key: TargetReservationKey, excludingOperationId: String? = nil) -> TargetReservationConflict? {
        lock.withLock {
            reservations.values.first {
                $0.operationId != excludingOperationId && $0.matches(key.overlaps)
            }.map(describeConflict)
        }
    }

    public func isReserved(key: TargetReservationKey) -> Bool {
        conflict(for: key) != nil
    }

    public func isReserved(browserExtensionInstanceId: String?, tabId: Int) -> Bool {
        if let browserExtensionInstanceId {
            return isReserved(key: .browser(extensionInstanceId: browserExtensionInstanceId, tabId: tabId))
        }
        return lock.withLock {
            reservations.values.contains { reservation in
                reservation.matches {
                    guard case .browser(_, let reservedTabId) = $0 else { return false }
                    return reservedTabId == tabId
                }
            }
        }
    }

    public func isReserved(pid: Int32, windowId: UInt32?) -> Bool {
        isReserved(key: .native(pid: pid, windowId: windowId))
    }

    public func operationIds(forTaskId taskId: String) -> [String] {
        lock.withLock { reservations.values.filter { $0.taskId == taskId }.map(\.operationId) }
    }

    public func operationIds(matching key: TargetReservationKey) -> [String] {
        lock.withLock { reservations.values.filter { $0.matches(key.overlaps) }.map(\.operationId) }
    }

    public var activeReservations: [TargetReservation] {
        lock.withLock { Array(reservations.values) }
    }

    private func describeConflict(_ reservation: TargetReservation) -> TargetReservationConflict {
        TargetReservationConflict(operationId: reservation.operationId, taskId: reservation.taskId, label: reservation.label)
    }
}
