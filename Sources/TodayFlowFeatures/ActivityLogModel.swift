import Foundation
import Observation
import SwiftUI
import TodayFlowCore
import TodayFlowDesign

/// The quick filters at the top of the Log window.
public enum ActivityLogFilter: String, CaseIterable, Identifiable, Sendable {
    case all, completed, added, changed, deleted

    public var id: String { rawValue }
    public var label: String { rawValue.capitalized }

    func matches(_ kind: ActivityEvent.Kind) -> Bool {
        switch self {
        case .all: true
        case .completed: kind == .completed
        case .added: kind == .created
        case .deleted: kind == .deleted
        case .changed: kind != .completed && kind != .created && kind != .deleted
        }
    }
}

/// Everything done on one day, newest first, from the activity table.
@MainActor
@Observable
public final class ActivityLogModel {
    public struct Entry: Identifiable, Hashable, Sendable {
        public let event: ActivityEvent
        public let taskTitle: String
        /// False when the task was deleted, so there is nothing to open.
        public let canOpen: Bool
        /// Autosaves of one edit are shown as a single entry.
        public var count = 1
        public var id: UUIDv7 { event.id }
        public var text: String { count > 1 ? "\(event.summary) ×\(count)" : event.summary }
        /// "Edited description" needs the task's name; "Completed “X”" has it.
        public var showsTitle: Bool { !taskTitle.isEmpty && !event.summary.contains(taskTitle) }
    }

    public var filter: ActivityLogFilter = .all
    public private(set) var day: Date
    public private(set) var entries: [Entry] = []
    public private(set) var hasLoaded = false

    public var shown: [Entry] { entries.filter { filter.matches($0.event.kind) } }
    public var isToday: Bool { calendar.isDate(day, inSameDayAs: clock()) }

    @ObservationIgnored private let activities: any ActivityRepository
    @ObservationIgnored private let repository: any WorkItemRepository
    @ObservationIgnored private let calendar: Calendar
    @ObservationIgnored private let clock: @Sendable () -> Date
    @ObservationIgnored private let onOpenTask: (@MainActor (UUIDv7) -> Void)?
    /// True until the user picks another day, so the log rolls over at midnight.
    @ObservationIgnored private var followsToday = true

    public init(
        activities: any ActivityRepository,
        repository: any WorkItemRepository,
        calendar: Calendar = .current,
        clock: @escaping @Sendable () -> Date = { .now },
        onOpenTask: (@MainActor (UUIDv7) -> Void)? = nil
    ) {
        self.activities = activities
        self.repository = repository
        self.calendar = calendar
        self.clock = clock
        self.onOpenTask = onOpenTask
        day = calendar.startOfDay(for: clock())
    }

    public func count(_ filter: ActivityLogFilter) -> Int {
        entries.count { filter.matches($0.event.kind) }
    }

    public func show(_ date: Date) async {
        let today = calendar.startOfDay(for: clock())
        day = min(calendar.startOfDay(for: date), today)
        followsToday = day == today
        await load()
    }

    public func shiftDay(by days: Int) async {
        await show(calendar.date(byAdding: .day, value: days, to: day) ?? day)
    }

    public func open(_ entry: Entry) {
        guard entry.canOpen else { return }
        onOpenTask?(entry.event.itemId)
    }

    public func load() async {
        if followsToday { day = calendar.startOfDay(for: clock()) }
        let start = day
        guard let end = calendar.date(byAdding: .day, value: 1, to: start) else { return }
        let events = await activities.events(from: start, to: end)
        let live = await repository.allItems()
        let deleted = await repository.deletedItems()
        // The user moved to another day while this one was loading.
        guard day == start else { return }

        let liveIds = Set(live.map(\.id))
        var titles: [UUIDv7: String] = [:]
        for item in deleted + live { titles[item.id] = item.title }

        var result: [Entry] = []
        for event in events {
            if let last = result.last, Self.repeats(event, last.event) {
                result[result.count - 1].count += 1
                continue
            }
            result.append(Entry(
                event: event,
                taskTitle: titles[event.itemId] ?? "",
                canOpen: liveIds.contains(event.itemId)
            ))
        }
        if result != entries { entries = result }
        hasLoaded = true
    }

    /// Typing saves several times and a drag renumbers a row more than once.
    private static func repeats(_ event: ActivityEvent, _ newer: ActivityEvent) -> Bool {
        (event.kind == .edited || event.kind == .reordered)
            && event.kind == newer.kind
            && event.itemId == newer.itemId
            && event.summary == newer.summary
            && newer.occurredAt.timeIntervalSince(event.occurredAt) < 600
    }
}

public extension ActivityEvent.Kind {
    var logSymbol: String {
        switch self {
        case .completed: "checkmark.circle.fill"
        case .created: "plus.circle.fill"
        case .deleted: "trash"
        case .reopened: "arrow.uturn.backward.circle"
        case .statusChanged: "circle.lefthalf.filled"
        case .priorityChanged: "flag"
        case .scheduled: "calendar"
        case .reordered, .reparented: "arrow.up.arrow.down"
        case .dropped, .attachmentAdded, .attachmentRemoved: "paperclip"
        case .linkAdded, .linkRemoved: "link"
        case .reminderSet, .reminderCleared: "bell"
        case .aiSuggested: "sparkles"
        case .edited: "pencil"
        case .other: "circle.dotted"
        }
    }

    var logColor: Color {
        switch self {
        case .completed: DesignTokens.Palette.success
        case .deleted: DesignTokens.Palette.danger
        case .created: DesignTokens.Palette.accent
        default: DesignTokens.Palette.textSecondary
        }
    }
}
