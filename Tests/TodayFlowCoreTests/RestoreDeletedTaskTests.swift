import Foundation
import Testing
@testable import TodayFlowCore

/// Undo after a mistaken delete: everything comes back as it was.
struct RestoreDeletedTaskTests {
    private let items = InMemoryWorkItemRepository()
    private let links = InMemoryLinkRepository()
    private var delete: DeleteTask { DeleteTask(itemRepository: items, linkRepository: links) }
    private var restore: RestoreDeletedTask { RestoreDeletedTask(itemRepository: items, linkRepository: links) }

    @Test func aDeletedTask_comesBackWithItsDetails() async throws {
        let task = WorkItem(title: "Call the bank", descriptionMd: "About the card", priority: .high, tags: ["money"])
        await items.seed(task)

        let deleted = try await delete.executeUndoably(task.id)
        #expect(await items.item(task.id) == nil)

        try await restore.execute(deleted)
        let back = try #require(await items.item(task.id))
        #expect(back.title == "Call the bank")
        #expect(back.descriptionMd == "About the card")
        #expect(back.tags == ["money"])
        #expect(back.priority == .high)
        #expect(back.deletedAt == nil)
        #expect(back.version > task.version) // a newer change, so it syncs
    }

    @Test func undo_putsTheDependencyChainBack() async throws {
        let a = WorkItem(title: "A"), b = WorkItem(title: "B"), c = WorkItem(title: "C")
        for item in [a, b, c] { await items.seed(item) }
        try await links.save(ItemLink(fromId: a.id, toId: b.id))
        try await links.save(ItemLink(fromId: b.id, toId: c.id))

        let deleted = try await delete.executeUndoably(b.id)
        try await restore.execute(deleted)

        let pairs = Set(await links.allLinks().map { [$0.fromId, $0.toId] })
        #expect(pairs == [[a.id, b.id], [b.id, c.id]]) // A → B → C again, no A → C shortcut
    }

    @Test func undo_givesAProjectItsTasksBack() async throws {
        let project = WorkItem(kind: .project, title: "Trip")
        let task = WorkItem(title: "Book flights", parentId: project.id)
        await items.seed(project)
        await items.seed(task)

        let deleted = try await delete.executeUndoably(project.id)
        #expect(await items.item(task.id)?.parentId == nil)
        try await restore.execute(deleted)
        #expect(await items.item(project.id) != nil)
        #expect(await items.item(task.id)?.parentId == project.id)
    }

    @Test func undo_ofDeleteWithChildren_bringsTheSubtasksBack() async throws {
        let project = WorkItem(kind: .project, title: "Trip")
        let task = WorkItem(title: "Book flights", parentId: project.id)
        await items.seed(project)
        await items.seed(task)

        let deleted = try await delete.executeUndoably(project.id, withChildren: true)
        #expect(await items.item(task.id) == nil)
        try await restore.execute(deleted)
        #expect(await items.item(task.id)?.parentId == project.id)
    }

    @Test func aChildMovedElsewhereAfterTheDelete_staysWhereItWasPut() async throws {
        let project = WorkItem(kind: .project, title: "Trip")
        let other = WorkItem(kind: .project, title: "Home")
        var task = WorkItem(title: "Book flights", parentId: project.id)
        for item in [project, other, task] { await items.seed(item) }

        let deleted = try await delete.executeUndoably(project.id)
        task = try #require(await items.item(task.id))
        task.parentId = other.id
        try await items.save(task)
        try await restore.execute(deleted)
        #expect(await items.item(task.id)?.parentId == other.id)
    }
}
