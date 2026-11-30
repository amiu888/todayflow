import Foundation
import GRDB
import Testing
import TodayFlowCore
import TodayFlowPersistence

private func activityDate(_ hour: Int) -> Date {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "UTC")!
    return calendar.date(
        from: DateComponents(year: 2026, month: 11, day: 4, hour: hour)
    )!
}

private struct ActivityStack {
    let queue: DatabaseQueue
    let items: GRDBWorkItemRepository
    let links: GRDBLinkRepository
    let attachments: GRDBAttachmentRepository
    let activity: GRDBActivityRepository

    init() throws {
        let queue = try TodayFlowDatabase.makeInMemory()
        self.queue = queue
        self.items = GRDBWorkItemRepository(queue: queue, actor: "tester")
        self.links = GRDBLinkRepository(queue: queue, actor: "tester")
        self.attachments = GRDBAttachmentRepository(queue: queue, actor: "tester")
        self.activity = GRDBActivityRepository(queue: queue)
    }
}

struct ActivityLogTests {
    @Test func save_recordsWhoCreatedTheItemAndWhen() async throws {
        let stack = try ActivityStack()
        let item = WorkItem(
            title: "Ship the release",
            startAt: activityDate(9),
            endAt: activityDate(17),
            updatedAt: activityDate(10)
        )
        try await stack.items.save(item)

        let events = await stack.activity.events(for: item.id)
        #expect(events.count == 1)
        #expect(events.first?.kind == .created)
        #expect(events.first?.summary == "Created “Ship the release”")
        #expect(events.first?.actor == "tester")
        #expect(events.first?.occurredAt == activityDate(10))
        #expect(events.first?.metadata["priority"] == "P3 Medium")
    }

    @Test func statusChange_recordsCompletedAndReopened() async throws {
        let stack = try ActivityStack()
        let item = WorkItem(title: "Ship", startAt: activityDate(9), endAt: activityDate(17))
        try await stack.items.save(item)

        try await SetStatus(repository: stack.items, deviceId: "test")
            .execute(item.id, to: .done, at: activityDate(15))
        try await SetStatus(repository: stack.items, deviceId: "test")
            .execute(item.id, to: .todo, at: activityDate(16))

        let events = await stack.activity.events(for: item.id)
        #expect(events.contains { $0.kind == .completed })
        #expect(events.contains { $0.kind == .reopened })
    }

    @Test func attachmentDrop_recordsSourceAppLocationAndTime() async throws {
        let stack = try ActivityStack()
        let item = WorkItem(title: "Screenshot task")
        try await stack.items.save(item)
        let attachment = Attachment(
            itemId: item.id,
            kind: .image,
            uti: "public.png",
            displayName: "shot.png",
            sourceApp: "com.apple.finder",
            reference: "/tmp/shot.png",
            metadata: ["origin": "drop"],
            createdAt: activityDate(11)
        )
        try await stack.attachments.save(attachment)

        let dropped = await stack.activity.events(for: item.id)
            .first { $0.kind == .dropped }
        #expect(dropped?.sourceApp == "com.apple.finder")
        #expect(dropped?.location == "/tmp/shot.png")
        #expect(dropped?.actor == "tester")
        #expect(dropped?.occurredAt == activityDate(11))
        #expect(dropped?.metadata["attachment_kind"] == "image")
        #expect(dropped?.metadata["uti"] == "public.png")
    }

    @Test func link_recordsAnEventOnBothItems() async throws {
        let stack = try ActivityStack()
        let prerequisite = WorkItem(title: "Approve")
        let dependent = WorkItem(title: "Publish")
        try await stack.items.save(prerequisite)
        try await stack.items.save(dependent)
        let link = ItemLink(
            fromId: prerequisite.id,
            toId: dependent.id,
            kind: .blocks,
            createdAt: activityDate(12)
        )
        try await stack.links.save(link)

        let fromEvents = await stack.activity.events(for: prerequisite.id)
            .filter { $0.kind == .linkAdded }
        let toEvents = await stack.activity.events(for: dependent.id)
            .filter { $0.kind == .linkAdded }

        #expect(fromEvents.first?.summary == "Now blocks “Publish”")
        #expect(toEvents.first?.summary == "Blocked by “Approve”")
        #expect(fromEvents.first?.occurredAt == activityDate(12))
    }

    @Test func recent_returnsNewestFirstAcrossItems() async throws {
        let stack = try ActivityStack()
        let first = WorkItem(title: "First")
        let second = WorkItem(title: "Second")
        try await stack.items.save(first)
        try await stack.items.save(second)

        let events = await stack.activity.recent(limit: 10)
        #expect(events.count == 2)
        #expect(events.map(\.itemId) == [second.id, first.id])
    }

    @Test func checklistContactsTagsAndTraysAreLogged() async throws {
        let stack = try ActivityStack()
        var item = WorkItem(title: "Ship")
        try await stack.items.save(item)
        item.tags = ["work"]
        try await stack.items.save(item)

        let actions = GRDBActionItemRepository(queue: stack.queue)
        var step = ActionItem(itemId: item.id, text: "Call Bo")
        try await actions.save(step)
        try await actions.save(step) // nothing changed, nothing logged
        step.isDone = true
        try await actions.save(step)
        try await actions.delete(step.id)

        let contacts = GRDBContactRepository(queue: stack.queue)
        let contact = Contact(firstName: "Ann", lastName: "Lee")
        try await contacts.save(contact)
        try await contacts.addContact(contact.id, toTask: item.id)
        try await contacts.addContact(contact.id, toTask: item.id)
        try await contacts.removeContact(contact.id, fromTask: item.id)

        let settings = GRDBSettingRepository(queue: stack.queue)
        func setTrays(_ trays: [WorkTray]) async throws {
            let json = String(decoding: try JSONEncoder().encode(trays), as: UTF8.self)
            try await settings.set(json, for: SettingKeys.workTrays)
        }
        var tray = WorkTray(name: "Now", itemIds: [item.id])
        try await setTrays([tray])
        try await setTrays([tray])
        tray.itemIds = []
        try await setTrays([tray])

        let summaries = await stack.activity.events(for: item.id).map(\.summary)
        #expect(Set(summaries) == [
            "Created “Ship”", "Added tag #work",
            "Added to-do “Call Bo”", "Checked to-do “Call Bo”", "Removed to-do “Call Bo”",
            "Added contact “Ann Lee”", "Removed contact “Ann Lee”",
            "Moved to tray “Now”", "Removed from tray “Now”",
        ])
        #expect(summaries.count == 9)
    }

    @Test func eventsInARange_includeTheStartAndExcludeTheEnd() async throws {
        let stack = try ActivityStack()
        for hour in [8, 9, 10, 11] {
            try await stack.items.save(WorkItem(title: "\(hour)", updatedAt: activityDate(hour)))
        }
        let events = await stack.activity.events(from: activityDate(9), to: activityDate(11))
        #expect(events.map(\.summary) == ["Created “10”", "Created “9”"])
    }
}
