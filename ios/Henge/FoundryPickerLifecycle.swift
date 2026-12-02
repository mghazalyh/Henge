import Foundation

/// SwiftUI sheet dismissal and UIKit delegate completion can arrive in either order.
struct FoundryPickerLifecycle {
    private(set) var requestID: UUID?
    private(set) var dismissed = false
    private(set) var completed = false

    var canStart: Bool { requestID == nil || dismissed }

    @discardableResult
    mutating func begin(_ id: UUID) -> Bool {
        guard canStart else { return false }
        requestID = id
        dismissed = false
        completed = false
        return true
    }

    @discardableResult
    mutating func dismiss(_ id: UUID) -> Bool {
        guard requestID == id, !dismissed else { return false }
        dismissed = true
        return true
    }

    @discardableResult
    mutating func acceptCallback(_ id: UUID) -> Bool {
        guard requestID == id, !completed else { return false }
        completed = true
        return true
    }
}
