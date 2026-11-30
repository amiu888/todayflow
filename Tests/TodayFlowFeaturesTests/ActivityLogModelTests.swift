#if canImport(AppKit)
import AppKit
import SwiftUI
import Testing
import TodayFlowCore
import TodayFlowFeatures

@MainActor
struct ActivityLogModelTests {
    private let calendar: Calendar = {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        return cal
    }()

    private func date(_ day: Int, _ hour: Int, _ minute: Int = 0) -> Date {
        calendar.date(from: DateComponents(year: 2026, month: 11, day: day, hour: hour, minute: minute))!
    }

    private func make(_ opened: @escaping @MainActor (UUIDv7) -> Void = { _ in }) async -> (ActivityLogModel, WorkItem) {
        let repository = InMemoryWorkItemRepository()
        let activities = InMemoryActivityRepository()
        let task = WorkItem(title: "Ship the release")
        await repository.seed(task)
        let gone = UUIDv7.new()
        for event in [
            ActivityEvent(itemId: task.id, kind: .created, summary: "Created “Ship the release”", occurredAt: date(16, 9)),
            ActivityEvent(itemId: task.id, kind: .edited, summary: "Edited description", occurredAt: date(17, 9, 1)),
            ActivityEvent(itemId: task.id, kind: .edited, summary: "Edited description", occurredAt: date(17, 9, 2)),
            ActivityEvent(itemId: task.id, kind: .priorityChanged, summary: "Priority: P3 Medium → P1 Urgent", occurredAt: date(17, 10)),
            ActivityEvent(itemId: task.id, kind: .completed, summary: "Completed “Ship the release”", occurredAt: date(17, 11)),
            ActivityEvent(itemId: gone, kind: .deleted, summary: "Deleted “Old task”", occurredAt: date(17, 12)),
        ] { await activities.seed(event) }
        let now = date(17, 15)
        let model = ActivityLogModel(
            activities: activities, repository: repository, calendar: calendar,
            clock: { now }, onOpenTask: opened
        )
        await model.load()
        return (model, task)
    }

    @Test func showsTodayNewestFirstAndMergesAutosaves() async {
        let (model, _) = await make()
        #expect(model.entries.map(\.event.kind) == [.deleted, .completed, .priorityChanged, .edited])
        #expect(model.entries.last?.count == 2)
        #expect(model.isToday)
    }

    @Test func filtersByWhatWasDone() async {
        let (model, _) = await make()
        model.filter = .completed
        #expect(model.shown.map(\.event.kind) == [.completed])
        model.filter = .changed
        #expect(model.shown.map(\.event.kind) == [.priorityChanged, .edited])
        #expect(model.count(.deleted) == 1)
    }

    @Test func clickingAnEntryOpensItsTaskUnlessDeleted() async throws {
        var opened: [UUIDv7] = []
        let (model, task) = await make { opened.append($0) }
        for entry in model.entries { model.open(entry) }
        #expect(opened == [task.id, task.id, task.id])
    }

    @Test func movesBetweenDaysButNeverIntoTheFuture() async {
        let (model, _) = await make()
        await model.shiftDay(by: -1)
        #expect(model.entries.map(\.event.kind) == [.created])
        #expect(!model.isToday)
        await model.shiftDay(by: 5)
        #expect(model.isToday)
        #expect(model.entries.count == 4)
    }

    /// `TODAYFLOW_WRITE_LOG_IMAGES=<folder> swift test --filter ActivityLogModel`
    @Test func writeImages() async throws {
        guard let folder = ProcessInfo.processInfo.environment["TODAYFLOW_WRITE_LOG_IMAGES"] else { return }
        _ = NSApplication.shared
        for (name, look, scheme) in [("dark", NSAppearance.Name.darkAqua, ColorScheme.dark), ("light", .aqua, .light)] {
            let (model, _) = await make()
            let host = NSHostingView(rootView: ActivityLogView(model: model).environment(\.colorScheme, scheme))
            host.appearance = NSAppearance(named: look)
            host.frame = NSRect(x: 0, y: 0, width: 600, height: 420)
            let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(400))
            let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            try #require(rep.representation(using: .png, properties: [:]))
                .write(to: URL(fileURLWithPath: folder).appendingPathComponent("log-\(name).png"))
        }
    }
}
#endif
