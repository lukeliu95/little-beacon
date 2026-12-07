import Foundation

/// How often each side talks to the server. The database sleeps only after five quiet minutes,
/// so a steady 30-second beat kept it awake around the clock. Each side now syncs often only while
/// somebody is there: a child using the Mac, or a parent looking at the window.
public enum SyncPace {
    public static let busy: TimeInterval = 30
    /// The child Mac is locked, on the screen saver, or its display is asleep.
    public static let childAway: TimeInterval = 30 * 60
    /// The parent window is closed or covered.
    public static let parentBackground: TimeInterval = 15 * 60
    /// The parent window is closed but the child was last seen using the Mac. The child's own
    /// 30-second beat keeps the database awake then, so checking more often costs almost nothing,
    /// and a child Mac that goes quiet is noticed within minutes instead of a quarter of an hour.
    public static let parentWatchingChild: TimeInterval = 3 * 60

    public static func idleInterval(
        for role: DeviceRole,
        childStatus: DeviceStatus? = nil,
        at now: Date = Date()
    ) -> TimeInterval {
        guard role == .parent else { return childAway }
        guard let childStatus, ChildSilence.isWorthWatching(childStatus, at: now) else { return parentBackground }
        return parentWatchingChild
    }

    /// How long the parent keeps calling the child Mac online without hearing from it. A child that
    /// said it was idle may stay quiet for a whole away interval.
    public static func onlineGrace(for category: ActivityCategory) -> TimeInterval {
        category == .idle ? childAway + 5 * 60 : 90
    }
}

/// A child Mac reports "not in use" before it sleeps, shuts down, logs out or quits with the exit
/// password. One that was last seen in use and then goes quiet was stopped some other way: the
/// background service stopped from Terminal, its pairing deleted, or simply the network or power.
public enum ChildSilence {
    /// Six missed 30-second syncs.
    public static let alertAfter: TimeInterval = 3 * 60
    /// The parent keeps checking every few minutes this long, then falls back to its slow beat.
    public static let watchFor: TimeInterval = 10 * 60
    /// Older silences are history, not news: a parent opening the app days later is not alerted.
    public static let forgetAfter: TimeInterval = 60 * 60

    public static func isUnexpected(_ status: DeviceStatus, at now: Date) -> Bool {
        guard let silence = silence(of: status, at: now) else { return false }
        return silence > alertAfter && silence < forgetAfter
    }

    public static func isWorthWatching(_ status: DeviceStatus, at now: Date) -> Bool {
        guard let silence = silence(of: status, at: now) else { return false }
        return silence < watchFor
    }

    private static func silence(of status: DeviceStatus, at now: Date) -> TimeInterval? {
        guard status.category != .idle, status.lastSeenAt != .distantPast else { return nil }
        return now.timeIntervalSince(status.lastSeenAt)
    }
}

/// Decides, on every tick, whether this tick should sync.
public struct SyncPacer: Equatable, Sendable {
    /// A tick that lands a moment early still counts, so a 30-second timer keeps a 30-second beat.
    static let tolerance: TimeInterval = 2

    public private(set) var lastSyncAt: Date?
    public private(set) var wasBusy = true

    public init() {}

    /// Switching between busy and quiet syncs at once: arriving should feel instant, and leaving
    /// tells the other side that the next sync may be a while.
    public mutating func shouldSync(busy: Bool, idleInterval: TimeInterval, at now: Date) -> Bool {
        defer { wasBusy = busy }
        guard let lastSyncAt else { return true }
        if busy != wasBusy { return true }
        let interval = busy ? SyncPace.busy : idleInterval
        return now.timeIntervalSince(lastSyncAt) >= interval - Self.tolerance
    }

    public mutating func recordSync(at date: Date) {
        lastSyncAt = date
    }
}
