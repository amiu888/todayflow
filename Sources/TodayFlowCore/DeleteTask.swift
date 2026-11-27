import Foundation

/// Deletes a work item, reconnecting any dependency chain it sat in the middle of
/// (driver.md §11 FR-32: "Removing a task from the middle of a chain reconnects its
/// predecessor to its successor").
///
/// Soft-deletes the item and merges the `.blocks` chain: for each predecessor →
/// item → successor, a direct predecessor → successor link is created, then every
/// link touching the item is removed.
///
/// Children are **never deleted by default** (driver.md §2: "Deleting a parent
/// never deletes children by default; children become unparented") — after the
/// soft-delete, each direct child is re-parented to the top level. Passing
/// `withChildren: true` takes the explicit "delete with children" option: every
/// descendant is soft-deleted along with the item, and their links are removed.
public struct DeleteTask: Sendable {
    public enum Error: Swift.Error, Equatable {
        case notFound
    }

    private let itemRepository: any WorkItemRepository
    private let linkRepository: any LinkRepository
    private let deviceId: String

    public init(
        itemRepository: any WorkItemRepository,
        linkRepository: any LinkRepository,
        deviceId: String = "local"
    ) {
        self.itemRepository = itemRepository
        self.linkRepository = linkRepository
        self.deviceId = deviceId
    }

    @discardableResult
    public func execute(
        _ id: UUIDv7,
        withChildren: Bool = false,
        at: Date = .now
    ) async throws -> WorkItem {
        try await executeUndoably(id, withChildren: withChildren, at: at).item
    }

    /// Deletes like `execute`, and returns everything the delete changed so
    /// `RestoreDeletedTask` can put it back (Undo after a mistaken delete).
    @discardableResult
    public func executeUndoably(
        _ id: UUIDv7,
        withChildren: Bool = false,
        at: Date = .now
    ) async throws -> DeletedTask {
        guard let item = await itemRepository.item(id) else { throw Error.notFound }

        let allLinks = await linkRepository.allLinks()
        let predecessors = allLinks.filter { $0.kind == .blocks && $0.toId == id }
        let successors = allLinks.filter { $0.kind == .blocks && $0.fromId == id }

        // Reconnect each predecessor directly to each successor (linked-list: ≤ 1 each).
        var added: [ItemLink] = []
        for pre in predecessors {
            for succ in successors {
                let merged = ItemLink(fromId: pre.fromId, toId: succ.toId, kind: .blocks, createdAt: at, deviceId: deviceId)
                try await linkRepository.save(merged)
                added.append(merged)
            }
        }

        // The explicit "delete with children" option (driver.md §2): every
        // descendant is soft-deleted with the item, links and all.
        let doomed: Set<UUIDv7> = withChildren
            ? await allDescendantIds(of: id)
            : []
        var removed: [ItemLink] = []
        for link in allLinks where link.fromId == id || link.toId == id
            || doomed.contains(link.fromId) || doomed.contains(link.toId) {
            try await linkRepository.delete(link.id)
            removed.append(link)
        }
        var deletedDescendants: [WorkItem] = []
        for descendantId in doomed {
            if let descendant = await itemRepository.item(descendantId) { deletedDescendants.append(descendant) }
            try await itemRepository.softDelete(descendantId, at: at)
        }

        try await itemRepository.softDelete(id, at: at)

        // The default: children survive, unparented (driver.md §2).
        var unparented: [UUIDv7] = []
        if !withChildren {
            for var child in await itemRepository.children(of: id) {
                child.parentId = nil
                child = child.touching(at)
                try await itemRepository.save(child)
                unparented.append(child.id)
            }
        }
        return DeletedTask(
            item: item, descendants: deletedDescendants,
            removedLinks: removed, addedLinks: added, unparentedChildIds: unparented
        )
    }

    /// Every live descendant of `id` (direct children, their children, …) via
    /// breadth-first traversal.
    private func allDescendantIds(of id: UUIDv7) async -> Set<UUIDv7> {
        var found = Set<UUIDv7>()
        var frontier = [id]
        while let current = frontier.popLast() {
            for child in await itemRepository.children(of: current) {
                guard found.insert(child.id).inserted else { continue }
                frontier.append(child.id)
            }
        }
        return found
    }
}

/// What one delete changed: enough to undo it exactly.
public struct DeletedTask: Hashable, Sendable {
    /// The task as it was before the delete.
    public var item: WorkItem
    /// Subtasks deleted with it ("delete with children").
    public var descendants: [WorkItem]
    public var removedLinks: [ItemLink]
    /// Links the delete made to keep a dependency chain connected.
    public var addedLinks: [ItemLink]
    /// Children that were moved to the top level.
    public var unparentedChildIds: [UUIDv7]
}

/// Undoes a delete: the task (and any subtasks deleted with it) come back as
/// they were, with their links and children. Saved as a newer change, so the
/// restore also reaches the other devices.
public struct RestoreDeletedTask: Sendable {
    private let itemRepository: any WorkItemRepository
    private let linkRepository: any LinkRepository

    public init(itemRepository: any WorkItemRepository, linkRepository: any LinkRepository) {
        self.itemRepository = itemRepository
        self.linkRepository = linkRepository
    }

    public func execute(_ deleted: DeletedTask, at: Date = .now) async throws {
        for item in [deleted.item] + deleted.descendants {
            var restored = item
            restored.deletedAt = nil
            try await itemRepository.save(restored.touching(at))
        }
        for link in deleted.addedLinks {
            try await linkRepository.delete(link.id)
        }
        for link in deleted.removedLinks {
            try await linkRepository.save(link)
        }
        for childId in deleted.unparentedChildIds {
            guard var child = await itemRepository.item(childId), child.parentId == nil else { continue }
            child.parentId = deleted.item.id
            try await itemRepository.save(child.touching(at))
        }
    }
}
