import Foundation
import Observation
import TodayFlowDesign
import TodayFlowCore
import TodayFlowRecognition

/// A row the Contacts sidebar can select. "All Contacts" is a value of its
/// own: with an optional group id as the selection, the row had nothing to
/// select, so clicking it after a group did nothing.
public enum ContactSidebarItem: Hashable, Sendable {
    case all
    case group(UUIDv7)
}

/// Why the contact list has no rows, so the list can say what to do next.
public enum ContactEmptyListReason: Equatable, Sendable {
    case noContacts
    case noSearchResults(String)
    /// The selected group (by name) has no contacts yet.
    case emptyGroup(String)
}

/// State and actions for the contacts window: groups, search, duplicates,
/// imports, and task associations.
@MainActor
@Observable
public final class ContactsViewModel {
    public private(set) var contacts: [Contact] = []
    public private(set) var groups: [ContactGroup] = []
    public private(set) var contactGroupIds: [UUIDv7: Set<UUIDv7>] = [:]
    /// Derived lookups rebuilt once per load so row rendering and sidebar
    /// badges stay O(1) instead of scanning every contact per row.
    public private(set) var contactGroups: [UUIDv7: [ContactGroup]] = [:]
    public private(set) var groupContactCounts: [UUIDv7: Int] = [:]
    public private(set) var duplicates: [[Contact]] = []
    public private(set) var selectedContactTasks: [WorkItem] = []
    public private(set) var isWorking = false
    public private(set) var lastError: String?
    public private(set) var lastMessage: String?

    public var selectedGroupID: UUIDv7? {
        didSet { if selectedGroupID != oldValue { refilter() } }
    }
    public var selectedContactID: UUIDv7?
    public var searchText = "" {
        didSet { if searchText != oldValue { refilter() } }
    }
    /// The rows of the contact list: the selected group and the search
    /// applied. Stored, and rebuilt only when one of its inputs changes, so
    /// drawing the list does not filter every contact again.
    public private(set) var filteredContacts: [Contact] = []

    // Import preview state.
    public var importFilter = ContactImportFilter()
    public private(set) var pendingImportRecords: [ImportedContact] = []
    public private(set) var importPlan: ContactImportPlan?
    public private(set) var importSourceLabel = ""
    public var isImporting = false

    /// Dropped contacts that match an existing one, waiting for the user.
    public private(set) var pendingDrops: [PendingContactDrop] = []
    @ObservationIgnored private var pendingDropTotal = 0
    @ObservationIgnored private var pendingDropsAdded = 0
    @ObservationIgnored private var pendingDropsReplaced = 0
    @ObservationIgnored private var pendingDropsMerged = 0
    @ObservationIgnored private var pendingDropsSkipped = 0

    @ObservationIgnored private let repository: any ContactRepository
    @ObservationIgnored private let workItems: any WorkItemRepository
    @ObservationIgnored private let deviceId: String
    @ObservationIgnored private let clock: @Sendable () -> Date
    @ObservationIgnored private var messageTask: Task<Void, Never>?
    /// Lowercased search text per contact, in `contacts` order. Built on the
    /// first search after a load.
    @ObservationIgnored private var searchIndex: [String] = []
    /// Saves of dropped contacts run one after another, in drop order.
    @ObservationIgnored private var moveQueue: Task<Void, Never>?
    public var onOpenTask: (@MainActor (UUIDv7) -> Void)?

    public init(
        repository: any ContactRepository,
        workItems: any WorkItemRepository,
        deviceId: String = "local",
        clock: @escaping @Sendable () -> Date = { .now },
        onOpenTask: (@MainActor (UUIDv7) -> Void)? = nil
    ) {
        self.repository = repository
        self.workItems = workItems
        self.deviceId = deviceId
        self.clock = clock
        self.onOpenTask = onOpenTask
    }

    /// The sidebar selection, backed by `selectedGroupID`.
    public var sidebarSelection: ContactSidebarItem {
        get { selectedGroupID.map(ContactSidebarItem.group) ?? .all }
        set {
            switch newValue {
            case .all: selectedGroupID = nil
            case .group(let id): selectedGroupID = id
            }
            showAVisibleContact()
        }
    }

    /// Keeps the detail pane on a contact that is in the list: after a
    /// change of group it showed someone who was not in that group.
    private func showAVisibleContact() {
        let visible = filteredContacts
        if let selectedContactID, visible.contains(where: { $0.id == selectedContactID }) {
            return
        }
        selectedContactID = visible.first?.id
    }

    public var selectedGroup: ContactGroup? {
        guard let selectedGroupID else { return nil }
        return groups.first { $0.id == selectedGroupID }
    }

    /// `nil` while the list has rows.
    public var emptyListReason: ContactEmptyListReason? {
        if contacts.isEmpty { return .noContacts }
        guard filteredContacts.isEmpty else { return nil }
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !query.isEmpty { return .noSearchResults(query) }
        if let selectedGroup { return .emptyGroup(selectedGroup.name) }
        return .noContacts
    }

    public var selectedContact: Contact? {
        guard let selectedContactID else { return nil }
        return contacts.first { $0.id == selectedContactID }
    }

    public var topLevelGroups: [ContactGroup] {
        groups.filter { $0.parentId == nil }
    }

    public func childGroups(of group: ContactGroup) -> [ContactGroup] {
        groups.filter { $0.parentId == group.id }
    }

    public func groupAndDescendantIds(_ id: UUIDv7) -> Set<UUIDv7> {
        guard let group = groups.first(where: { $0.id == id }) else { return [id] }
        var ids: Set<UUIDv7> = [id]
        if group.parentId == nil {
            for child in childGroups(of: group) { ids.insert(child.id) }
        }
        return ids
    }

    public func sourceGroupId(for contact: Contact) -> UUIDv7? {
        guard let selectedGroupID,
              (contactGroupIds[contact.id] ?? []).contains(selectedGroupID)
        else { return nil }
        return selectedGroupID
    }

    private func refilter() {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let allowedGroups = selectedGroupID.map(groupAndDescendantIds)
        guard allowedGroups != nil || !query.isEmpty else {
            filteredContacts = contacts
            return
        }
        if !query.isEmpty, searchIndex.count != contacts.count {
            searchIndex = contacts.map(\.searchText)
        }
        var rows: [Contact] = []
        for (index, contact) in contacts.enumerated() {
            if let allowedGroups,
               (contactGroupIds[contact.id] ?? []).isDisjoint(with: allowedGroups)
            {
                continue
            }
            if !query.isEmpty, !searchIndex[index].contains(query) { continue }
            rows.append(contact)
        }
        filteredContacts = rows
    }

    public func groups(for contact: Contact) -> [ContactGroup] {
        contactGroups[contact.id] ?? []
    }

    public func contactCount(in group: ContactGroup) -> Int {
        groupContactCounts[group.id] ?? 0
    }

    public func load() async {
        isWorking = true
        defer { isWorking = false }
        contacts = await repository.contacts()
        groups = await repository.groups()
        // A group deleted here or on another device must not keep filtering
        // the list down to nothing.
        if let selectedGroupID, !groups.contains(where: { $0.id == selectedGroupID }) {
            self.selectedGroupID = nil
        }
        // One query for every group membership instead of one per contact.
        contactGroupIds = await repository.groupMemberships()
            .mapValues { Set($0) }
        rebuildDerivedLookups()
        searchIndex = []
        refilter()
        duplicates = ContactDeduplicator.duplicateGroups(in: contacts)
        // Nothing selected, or the selected contact is gone: show the first
        // one in the list (of the selected group, when there is one).
        if selectedContactID == nil
            || !contacts.contains(where: { $0.id == selectedContactID })
        {
            selectedContactID = filteredContacts.first?.id
        }
        if let selectedContactID {
            await loadTasks(for: selectedContactID)
        }
    }

    private func rebuildDerivedLookups() {
        let groupById = Dictionary(uniqueKeysWithValues: groups.map { ($0.id, $0) })
        let order = Dictionary(
            uniqueKeysWithValues: groups.enumerated().map { ($1.id, $0) }
        )
        var byContact: [UUIDv7: [ContactGroup]] = [:]
        var counts: [UUIDv7: Int] = [:]
        for (contactId, ids) in contactGroupIds {
            let matched = ids.compactMap { groupById[$0] }
                .sorted { (order[$0.id] ?? 0) < (order[$1.id] ?? 0) }
            if !matched.isEmpty {
                byContact[contactId] = matched
            }
            // Count a contact once per group. A parent also counts contacts
            // that only belong to one of its subgroups.
            var counted: Set<UUIDv7> = []
            for group in matched {
                counted.insert(group.id)
                if let parentId = group.parentId, groupById[parentId] != nil {
                    counted.insert(parentId)
                }
            }
            for id in counted {
                counts[id, default: 0] += 1
            }
        }
        contactGroups = byContact
        groupContactCounts = counts
    }

    public func selectContact(_ id: UUIDv7?) async {
        selectedContactID = id
        if let id { await loadTasks(for: id) } else { selectedContactTasks = [] }
    }

    private func loadTasks(for contactId: UUIDv7) async {
        let ids = Set(await repository.taskIds(forContact: contactId))
        var tasks: [WorkItem] = []
        if ids.count <= 40 {
            // A click on a contact used to read every task in the app.
            for id in ids {
                if let item = await workItems.item(id) { tasks.append(item) }
            }
        } else {
            tasks = await workItems.allItems().filter { ids.contains($0.id) }
        }
        // The answer for a contact the user has already clicked away from.
        guard selectedContactID == contactId else { return }
        selectedContactTasks = tasks.sorted { $0.displayOrder < $1.displayOrder }
    }

    public func save(_ draft: Contact, groupIds: Set<UUIDv7>) async {
        isWorking = true
        defer { isWorking = false }
        lastError = nil
        do {
            var contact = draft
            let now = clock()
            if let existing = contacts.first(where: { $0.id == draft.id }) {
                contact.version = existing.version + 1
                contact.createdAt = existing.createdAt
            } else {
                contact.version = 1
                contact.createdAt = now
            }
            contact.updatedAt = now
            contact.deviceId = deviceId
            try await repository.save(contact)
            try await repository.setGroups(Array(groupIds), for: contact.id)
            await load()
            selectedContactID = contact.id
            await loadTasks(for: contact.id)
        } catch {
            lastError = error.localizedDescription
        }
    }

    public func delete(_ contact: Contact) async {
        do {
            try await repository.delete(contact.id, at: clock())
            if selectedContactID == contact.id { selectedContactID = nil }
            await load()
        } catch {
            lastError = error.localizedDescription
        }
    }

    public func addGroup(name: String, parentId: UUIDv7? = nil) async {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if let parentId {
            guard let parent = groups.first(where: { $0.id == parentId }),
                  parent.parentId == nil
            else {
                flash("Groups can only be two levels deep.")
                return
            }
        }
        let siblings = groups.filter { $0.parentId == parentId }
        let lastOrder = siblings.map(\.sortOrder)
            .max(by: FractionalIndex.isLessThan)
        let order = FractionalIndex.midpoint(lastOrder, nil)
        let now = clock()
        let group = ContactGroup(
            name: trimmed,
            parentId: parentId,
            colorHex: DesignTokens.TrayPalette.colorHex(at: groups.count),
            sortOrder: order,
            createdAt: now,
            updatedAt: now,
            deviceId: deviceId
        )
        try? await repository.saveGroup(group)
        await load()
    }

    /// Reparents a group. Only two levels are allowed, and a group that owns
    /// subgroups cannot itself become a subgroup.
    public func moveGroup(_ group: ContactGroup, toParent parentId: UUIDv7?) async {
        if let parentId {
            guard parentId != group.id,
                  let parent = groups.first(where: { $0.id == parentId }),
                  parent.parentId == nil
            else {
                flash("Choose a top-level group.")
                return
            }
            guard !groups.contains(where: { $0.parentId == group.id }) else {
                flash("A group with subgroups cannot become a subgroup.")
                return
            }
        }
        let siblings = groups.filter { $0.parentId == parentId && $0.id != group.id }
        let lastOrder = siblings.map(\.sortOrder)
            .max(by: FractionalIndex.isLessThan)
        var updated = group
        updated.parentId = parentId
        updated.sortOrder = FractionalIndex.midpoint(lastOrder, nil)
        updated.updatedAt = clock()
        updated.version += 1
        try? await repository.saveGroup(updated)
        await load()
        if parentId == nil {
            flash("Moved \(group.name) to the top level.")
        } else if let parent = groups.first(where: { $0.id == parentId }) {
            flash("Moved \(group.name) under \(parent.name).")
        }
    }

    public func renameGroup(_ group: ContactGroup, to name: String) async {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        var updated = group
        updated.name = trimmed
        updated.updatedAt = clock()
        updated.version += 1
        try? await repository.saveGroup(updated)
        await load()
    }

    public func deleteGroup(_ group: ContactGroup) async {
        try? await repository.deleteGroup(group.id)
        if selectedGroupID == group.id { selectedGroupID = nil }
        await load()
        flash("Deleted group \(group.name). Subgroups moved to the top level.")
    }

    public func refreshDuplicates() {
        duplicates = ContactDeduplicator.duplicateGroups(in: contacts)
    }

    public func merge(_ contactsToMerge: [Contact], into primary: Contact) async {
        guard contactsToMerge.count > 1 else { return }
        let now = clock()
        let merged = ContactMerger.merge(contactsToMerge, primary: primary, at: now)
        let sourceIds = contactsToMerge.map(\.id).filter { $0 != primary.id }
        do {
            try await repository.merge(sourceIds, into: merged, at: now)
            await load()
            selectedContactID = primary.id
        } catch {
            lastError = error.localizedDescription
        }
    }

    public func autoMergeDuplicates() async {
        for group in duplicates {
            guard let primary = group.first else { continue }
            await merge(group, into: primary)
        }
        refreshDuplicates()
    }

    /// A drop on a group, All Contacts or the list. A contact dragged inside
    /// the app moves at once; anything else is read as a contact card (vCard,
    /// CSV or text) and imported.
    public func handleDrop(_ providers: [NSItemProvider], into groupId: UUIDv7?) -> Bool {
        guard !providers.isEmpty else { return false }
        if let payload = ContactDragSession.take(for: providers) {
            if let change = applyMove(payload, into: groupId) {
                save(change)
            }
            return true
        }
        Task {
            let payloads = await ContactDragPayload.loadAll(from: providers)
            if payloads.isEmpty {
                await importDroppedContacts(providers, into: groupId)
            } else {
                for payload in payloads {
                    await moveContact(payload, into: groupId)
                }
            }
        }
        return true
    }

    /// Moves a contact between groups. A drag from All Contacts adds the group
    /// without removing any other membership; a drag from a group moves it.
    public func moveContact(_ payload: ContactDragPayload, into groupId: UUIDv7?) async {
        guard let change = applyMove(payload, into: groupId) else { return }
        await save(change).value
    }

    private struct GroupMove {
        let contactId: UUIDv7
        let sourceGroupId: UUIDv7?
        let targetGroupId: UUIDv7?
    }

    /// Shows the move right away, from what is already loaded: the lists,
    /// the counts and the message. The database write follows in `save`.
    /// Reloading every contact first made a drop take over a second.
    private func applyMove(_ payload: ContactDragPayload, into groupId: UUIDv7?) -> GroupMove? {
        guard let contact = contacts.first(where: { $0.id == payload.contactId })
        else { return nil }
        // Dropped back on the group it came from: nothing to do.
        if let groupId, payload.sourceGroupId == groupId { return nil }
        var groupIds = contactGroupIds[contact.id] ?? []
        let group = groupId.flatMap { id in groups.first { $0.id == id } }
        let wasMember = groupId.map(groupIds.contains) ?? false
        if payload.sourceGroupId == nil, wasMember, let group {
            flash("\(contact.displayName) is already in \(group.name).")
            return nil
        }
        if let source = payload.sourceGroupId {
            groupIds.remove(source)
        }
        if let groupId {
            groupIds.insert(groupId)
        } else if payload.sourceGroupId == nil {
            return nil
        }
        lastError = nil
        setGroupsInMemory(groupIds, for: contact.id)
        if let group {
            // From All Contacts the other groups are kept, so it is an add.
            let verb = payload.sourceGroupId == nil ? "Added" : "Moved"
            flash("\(verb) \(contact.displayName) to \(group.name).")
        } else {
            flash("Removed \(contact.displayName) from the group.")
        }
        return GroupMove(
            contactId: contact.id,
            sourceGroupId: payload.sourceGroupId,
            targetGroupId: groupId
        )
    }

    private func setGroupsInMemory(_ groupIds: Set<UUIDv7>, for contactId: UUIDv7) {
        contactGroupIds[contactId] = groupIds.isEmpty ? nil : groupIds
        rebuildDerivedLookups()
        refilter()
        // A contact moved out of the group on screen leaves the list.
        let before = selectedContactID
        showAVisibleContact()
        if let selectedContactID, selectedContactID != before {
            Task { await loadTasks(for: selectedContactID) }
        } else if selectedContactID == nil {
            selectedContactTasks = []
        }
    }

    /// Returns once every dropped contact has been written to the database.
    public func waitForSaves() async {
        await moveQueue?.value
    }

    @discardableResult
    private func save(_ move: GroupMove) -> Task<Void, Never> {
        let previous = moveQueue
        let task = Task { @MainActor [weak self] in
            await previous?.value
            await self?.write(move)
        }
        moveQueue = task
        return task
    }

    /// Applies the move to what the database holds now, which is the same
    /// rule as before, then brings the window in line if the two differed.
    private func write(_ move: GroupMove) async {
        var groupIds = Set(await repository.groupIds(for: move.contactId))
        if let source = move.sourceGroupId { groupIds.remove(source) }
        if let target = move.targetGroupId { groupIds.insert(target) }
        do {
            try await repository.setGroups(Array(groupIds), for: move.contactId)
            if (contactGroupIds[move.contactId] ?? []) != groupIds {
                setGroupsInMemory(groupIds, for: move.contactId)
            }
        } catch {
            // Not saved: show what is really stored, and say so.
            await load()
            lastMessage = nil
            lastError = error.localizedDescription
        }
    }

    /// Imports vCard/CSV/text contacts dropped from another app. Each one is
    /// added as a new contact; one that matches an existing contact waits in
    /// `pendingDrops` for the user to Keep Both, Replace or Merge.
    public func importDroppedContacts(
        _ providers: [NSItemProvider],
        into groupId: UUIDv7?
    ) async {
        let records = await ContactProviderImporter.contacts(from: providers)
        await importDropped(records, into: groupId)
    }

    public func importDropped(_ records: [ImportedContact], into groupId: UUIDv7?) async {
        guard !records.isEmpty else {
            flash("No contact details found in that drop.")
            return
        }
        let freshContacts = await repository.contacts()
        let freshGroups = await repository.groups()
        var fresh: [ImportedContact] = []
        var matched: [PendingContactDrop] = []
        for record in records {
            if let match = ContactMatcher.match(for: record, in: freshContacts) {
                matched.append(PendingContactDrop(imported: record, match: match, groupId: groupId))
            } else {
                fresh.append(record)
            }
        }
        var added = 0
        if !fresh.isEmpty {
            var plan = ContactImporter().plan(
                importing: fresh,
                existing: [],
                existingGroups: freshGroups,
                deviceId: deviceId,
                now: clock()
            )
            if let groupId {
                for contact in plan.contacts {
                    plan.groupAssignments[contact.id, default: []].append(groupId)
                }
            }
            do {
                try await repository.applyImport(plan)
                added = plan.contacts.count
            } catch {
                lastError = error.localizedDescription
                return
            }
        }
        await load()
        pendingDrops.append(contentsOf: matched)
        pendingDropTotal += matched.count
        pendingDropsAdded += added
        if pendingDrops.isEmpty { finishPendingDrops() }
    }

    /// Applies the user's choice to the first waiting contact.
    public func resolvePendingDrop(_ choice: ContactDropChoice) async {
        guard let pending = pendingDrops.first else { return }
        let now = clock()
        let incoming = pending.imported.contact(deviceId: deviceId, at: now)
        let current = await repository.contact(pending.match.existing.id) ?? pending.match.existing
        do {
            var contact = current
            if let changed = choice.contactToSave(existing: current, dropped: incoming, at: now) {
                try await repository.save(changed)
                contact = changed
            }
            if let groupId = pending.groupId {
                let existing = Set(await repository.groupIds(for: contact.id))
                try await repository.setGroups(Array(existing.union([groupId])), for: contact.id)
            }
            switch choice {
            case .keepBoth: pendingDropsAdded += 1
            case .replace: pendingDropsReplaced += 1
            case .merge: pendingDropsMerged += 1
            case .useExisting: pendingDropsSkipped += 1
            }
            Diagnostics.log("contacts", "drop into Contacts choice=\(choice.logName) contact=\(contact.id)")
        } catch {
            lastError = error.localizedDescription
        }
        pendingDrops.removeFirst()
        await load()
        if pendingDrops.isEmpty { finishPendingDrops() }
    }

    /// Leaves the first waiting contact out.
    public func skipPendingDrop() {
        guard !pendingDrops.isEmpty else { return }
        pendingDrops.removeFirst()
        pendingDropsSkipped += 1
        if pendingDrops.isEmpty { finishPendingDrops() }
    }

    /// Leaves out every waiting contact.
    public func cancelPendingDrops() {
        pendingDropsSkipped += pendingDrops.count
        pendingDrops.removeAll()
        finishPendingDrops()
    }

    /// "2 of 3" for the compare window.
    public var pendingDropProgress: String? {
        guard pendingDropTotal > 1 else { return nil }
        return "\(pendingDropTotal - pendingDrops.count + 1) of \(pendingDropTotal)"
    }

    private func finishPendingDrops() {
        var parts: [String] = []
        if pendingDropsAdded > 0 { parts.append("Added \(pendingDropsAdded)") }
        if pendingDropsReplaced > 0 { parts.append("replaced \(pendingDropsReplaced)") }
        if pendingDropsMerged > 0 { parts.append("merged \(pendingDropsMerged)") }
        if pendingDropsSkipped > 0 { parts.append("skipped \(pendingDropsSkipped)") }
        if !parts.isEmpty {
            var text = parts.joined(separator: " · ")
            text = text.prefix(1).uppercased() + text.dropFirst()
            flash(text + (pendingDropsAdded + pendingDropsReplaced + pendingDropsMerged + pendingDropsSkipped == 1 ? " contact." : " contacts."))
        }
        pendingDropTotal = 0
        pendingDropsAdded = 0
        pendingDropsReplaced = 0
        pendingDropsMerged = 0
        pendingDropsSkipped = 0
    }

    private func flash(_ message: String) {
        lastMessage = message
        messageTask?.cancel()
        messageTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled else { return }
            self?.lastMessage = nil
        }
    }

    // MARK: - Import

    public func prepareImport(_ records: [ImportedContact], source: String) {
        pendingImportRecords = records
        importSourceLabel = source
        recomputeImportPlan()
    }

    public func recomputeImportPlan() {
        guard !pendingImportRecords.isEmpty else {
            importPlan = nil
            return
        }
        importPlan = ContactImporter().plan(
            importing: pendingImportRecords,
            existing: contacts,
            existingGroups: groups,
            filter: importFilter,
            deviceId: deviceId,
            now: clock()
        )
    }

    public func clearImport() {
        pendingImportRecords = []
        importPlan = nil
        importSourceLabel = ""
        importFilter = ContactImportFilter()
    }

    public func applyImport() async {
        guard !pendingImportRecords.isEmpty else { return }
        isImporting = true
        defer { isImporting = false }
        do {
            // Recompute against the latest store state: the preview may be
            // minutes old, and importing against a stale snapshot duplicates
            // contacts or overwrites newer edits.
            let freshContacts = await repository.contacts()
            let freshGroups = await repository.groups()
            let plan = ContactImporter().plan(
                importing: pendingImportRecords,
                existing: freshContacts,
                existingGroups: freshGroups,
                filter: importFilter,
                deviceId: deviceId,
                now: clock()
            )
            guard !plan.contacts.isEmpty else { return }
            try await repository.applyImport(plan)
            clearImport()
            await load()
        } catch {
            lastError = error.localizedDescription
        }
    }
}


/// A dropped contact that matches one already in Contacts.
public struct PendingContactDrop: Identifiable, Hashable, Sendable {
    public let id = UUID()
    public var imported: ImportedContact
    public var match: ContactMatch
    public var groupId: UUIDv7?
}
