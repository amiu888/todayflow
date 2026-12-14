import Foundation
import Observation
import TodayFlowCore

/// Text the user typed into the task window but has not added yet. Closing
/// the window asks before throwing any of it away.
public struct DetailDrafts: Equatable, Sendable {
    /// The "Add a note…" box.
    public var note = ""
    /// The note open for editing, and its text so far.
    public var editingNoteId: String?
    public var editingNoteText = ""
    /// The "add a step" field of the checklist.
    public var checklistItem = ""
    /// The "add a subtask" field.
    public var subtaskTitle = ""

    public init() {}
}

/// The editable fields of the detail window (driver.md FR-20, FR-22).
///
/// Grouped into one struct so the view can bind with a single `$model.edit`
/// and so the NL date re-parse can guard on which fields actually changed
/// (same pattern as `CaptureViewModel.draft`).
public struct DetailEdit: Hashable, Sendable {
    public var title: String
    public var descriptionMd: String
    public var summary: String
    public var startAt: Date
    public var endAt: Date
    public var estimatedMinutes: Int?

    public init(
        title: String = "",
        descriptionMd: String = "",
        summary: String = "",
        startAt: Date = .now,
        endAt: Date = .now,
        estimatedMinutes: Int? = nil
    ) {
        self.title = title
        self.descriptionMd = descriptionMd
        self.summary = summary
        self.startAt = startAt
        self.endAt = endAt
        self.estimatedMinutes = estimatedMinutes
    }

    public init(item: WorkItem) {
        self.init(
            title: item.title,
            descriptionMd: item.descriptionMd,
            summary: item.summary,
            startAt: item.startAt,
            endAt: item.endAt,
            estimatedMinutes: item.estimatedMinutes
        )
    }
}

/// The Jira-style task detail window model (driver.md FR-20, FR-21, FR-22).
///
/// Owns one loaded item and everything the window shows around it: the
/// editable fields, the derived status, attachments, children, links
/// (blockers / blockings / related), the parent, and the progress roll-up.
///
/// Persistence is commit-on-interaction: text and date edits accumulate in
/// `edit` and `commit()` writes them; discrete actions (status, priority,
/// complete, move, delete) go through the Core use cases immediately. Each
/// action first commits any pending inline edits, so a click never loses
/// what the user just typed.
@MainActor
@Observable
public final class DetailViewModel {
    /// FR-22 compact date shortcuts for the due time.
    public enum DateShortcut: String, CaseIterable, Identifiable, Sendable {
        case todayEOB
        case tomorrowEOB
        case plusOneHour
        case nextMonday

        public var id: String { rawValue }

        public var label: String {
            switch self {
            case .todayEOB: return "Today EOB"
            case .tomorrowEOB: return "Tomorrow EOB"
            case .plusOneHour: return "+1 hour"
            case .nextMonday: return "Next Monday"
            }
        }
    }

    // MARK: Observed state

    /// The loaded item — the source of truth for everything the window shows.
    /// `nil` before `load()` succeeds and after `delete()`.
    public private(set) var item: WorkItem?

    /// The editable fields (FR-22 inline editing). Mutating `title` or
    /// `descriptionMd` re-resolves NL dates; manual dates survive when no
    /// expression is found.
    public var edit: DetailEdit = DetailEdit() {
        didSet {
            guard !isApplying else { return }
            guard oldValue.title != edit.title
                || oldValue.descriptionMd != edit.descriptionMd
            else { return }
            reparseDates()
        }
    }

    /// The item's stored status (todo / inProgress / done / cancelled).
    public private(set) var status: Status = .todo

    /// The presentation status: `.blocked` while a prerequisite is open.
    public private(set) var displayStatus: Status = .todo

    public private(set) var attachments: [Attachment] = []
    /// Contacts linked to this task (many-to-many).
    public private(set) var contacts: [Contact] = []
    /// Every contact, for the add-contact picker.
    public private(set) var allContacts: [Contact] = []
    public private(set) var children: [WorkItem] = []
    /// Checkable steps inside this item.
    public private(set) var actions: [ActionItem] = []
    /// What the last delete changed, so the host can offer Undo.
    public private(set) var deletedTask: DeletedTask?
    /// Projects the current task can be moved under.
    public private(set) var availableProjects: [WorkItem] = []
    /// Prerequisites: the `from` end of `.blocks` links pointing at the item.
    public private(set) var blockers: [WorkItem] = []
    /// Dependents: the `to` end of `.blocks` links from the item.
    public private(set) var blockings: [WorkItem] = []
    /// Soft associations (`.relatesTo`), both directions, de-duplicated.
    public private(set) var related: [WorkItem] = []
    /// Items the "Add link" menu can point at (FR-30).
    public private(set) var linkCandidates: [WorkItem] = []
    /// Tasks that look related (same ticket, thread, contact, tags), best first.
    public private(set) var linkSuggestions: [RelatedSuggestion] = []
    /// Already-linked tasks and how ("Related", "Blocked by", "Blocks").
    public private(set) var linkedAs: [UUIDv7: String] = [:]
    /// Unfiled tasks that clearly belong with this one (same ticket, thread).
    public struct RelatedHint: Hashable, Sendable {
        public var count: Int
        public var reason: String
    }
    public private(set) var relatedHint: RelatedHint?
    /// Tags used on other tasks, most used first (for Add tag suggestions).
    public private(set) var knownTags: [String] = []
    /// Newest-first audit trail for the Activity section (FR-20).
    public private(set) var activity: [ActivityEvent] = []
    /// The task's optional custom reminder (FR-42).
    public private(set) var reminder: Reminder?
    /// Editable reminder date shown by the detail sheet.
    public var reminderDate: Date = .now
    public private(set) var parent: WorkItem?
    public private(set) var progress: RollUpProgress.Result =
        .init(done: 0, total: 0, fraction: 0)

    public private(set) var isLoading = false
    public private(set) var isSaving = false
    public private(set) var lastError: String?
    /// Timestamp of the last successful write, for the visible “Saved” state.
    public private(set) var lastSavedAt: Date?

    /// Optional AI client, set by the host only when AI and the "Break down"
    /// feature are enabled (driver.md §8). Suggestions are never persisted
    /// until the user chooses them.
    public var assistant: (any AIAssistant)?
    /// Optional grammar/spelling corrector, enabled by the "Correct spelling
    /// & grammar" feature toggle.
    public var corrector: (any AIAssistant)?
    public private(set) var isCorrectingText = false
    public private(set) var subtaskSuggestions: [SubtaskSuggestion] = []
    public private(set) var isSuggestingSubtasks = false
    /// True once `delete()` succeeded; the host should close the window.
    public private(set) var isDeleted = false

    /// The item's priority, or the default while the item is unloaded.
    public var priority: Priority { item?.priority ?? .default }

    /// True when the host supplied reminder storage (the production app does).
    public var remindersAvailable: Bool { reminderRepository != nil }

    /// Text typed into the window but not added yet. It lives here, not in
    /// the views, so closing the window can see it and offer to save it.
    public var drafts = DetailDrafts()

    /// The host's "close the window" hook, called after a successful delete.
    @ObservationIgnored public var onClosed: (@MainActor () -> Void)?
    /// Called after a bottom-bar button (Save, Complete, …) succeeded; the host closes the
    /// window and shows a brief "Saved" confirmation.
    @ObservationIgnored public var onSavedAndClosed: (@MainActor (_ message: String) -> Void)?
    /// The last queued save, so saves never overlap or get dropped.
    @ObservationIgnored private var saveChain: Task<Bool, Never>?

    // MARK: Dependencies

    @ObservationIgnored private let itemId: UUIDv7
    @ObservationIgnored private let repository: any WorkItemRepository
    @ObservationIgnored private let linkRepository: any LinkRepository
    @ObservationIgnored private let attachmentRepository: any AttachmentRepository
    @ObservationIgnored private let contactRepository: (any ContactRepository)?
    @ObservationIgnored private let activityRepository: (any ActivityRepository)?
    @ObservationIgnored private let reminderRepository: (any ReminderRepository)?
    @ObservationIgnored private let actionRepository: (any ActionItemRepository)?
    @ObservationIgnored private let calendar: WorkCalendar
    @ObservationIgnored private let deviceId: String
    @ObservationIgnored private let clock: @Sendable () -> Date

    /// While `load()` or an action applies values to `edit`, suppress the NL
    /// re-parse — loading must not rewrite the stored dates from expressions
    /// that happen to sit in the stored title or description.
    @ObservationIgnored private var isApplying = false

    public init(
        itemId: UUIDv7,
        repository: any WorkItemRepository,
        linkRepository: any LinkRepository,
        attachmentRepository: any AttachmentRepository,
        contactRepository: (any ContactRepository)? = nil,
        activityRepository: (any ActivityRepository)? = nil,
        reminderRepository: (any ReminderRepository)? = nil,
        actionRepository: (any ActionItemRepository)? = nil,
        calendar: WorkCalendar = .standard,
        deviceId: String = "local",
        clock: @escaping @Sendable () -> Date = { .now },
        onClosed: (@MainActor () -> Void)? = nil
    ) {
        self.itemId = itemId
        self.repository = repository
        self.linkRepository = linkRepository
        self.attachmentRepository = attachmentRepository
        self.contactRepository = contactRepository
        self.activityRepository = activityRepository
        self.reminderRepository = reminderRepository
        self.actionRepository = actionRepository
        self.calendar = calendar
        self.deviceId = deviceId
        self.clock = clock
        self.onClosed = onClosed
    }

    // MARK: Loading

    /// Loads the item and every section the window shows. Idempotent — the
    /// view calls it on appear, and the actions call it after each write.
    public func load() async {
        isLoading = true
        defer { isLoading = false }
        // Keep a failed-save message visible until the user saves again.
        if lastError?.hasPrefix(Self.saveFailurePrefix) != true { lastError = nil }

        guard let loaded = await repository.item(itemId) else {
            item = nil
            return
        }

        // A reload (for example after an attachment drop) must not wipe
        // text the user has typed but not saved yet: keep every field they
        // changed and take the stored value for the rest.
        let previous = item
        let typed = edit
        item = loaded
        status = loaded.status
        isApplying = true
        var fresh = DetailEdit(item: loaded)
        if let previous {
            let base = DetailEdit(item: previous)
            if typed.title != base.title { fresh.title = typed.title }
            if typed.descriptionMd != base.descriptionMd { fresh.descriptionMd = typed.descriptionMd }
            if typed.summary != base.summary { fresh.summary = typed.summary }
            if typed.startAt != base.startAt { fresh.startAt = typed.startAt }
            if typed.endAt != base.endAt { fresh.endAt = typed.endAt }
            if typed.estimatedMinutes != base.estimatedMinutes {
                fresh.estimatedMinutes = typed.estimatedMinutes
            }
        }
        edit = fresh
        isApplying = false

        await reloadRelated()
    }

    /// Picks up a summary written in the background (email capture) without
    /// overwriting a summary the user has started editing.
    public func refreshSummaryIfEmpty() async {
        guard let current = item,
              edit.summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let latest = await repository.item(current.id),
              !latest.summary.isEmpty
        else { return }
        item = latest
        edit.summary = latest.summary
    }

    /// Refreshes the sections that depend on other items: attachments,
    /// children, links, parent, and the progress roll-up — and re-derives the
    /// presentation status from the current blockers.
    private func reloadRelated() async {
        guard let item = item else { return }

        async let loadedAttachments = attachmentRepository.attachments(for: item.id)
        async let loadedChildren = repository.children(of: item.id)
        async let linksTo = linkRepository.links(to: item.id)
        async let linksFrom = linkRepository.links(from: item.id)
        async let loadedAllItems = repository.allItems()
        let (atts, kids, toLinks, fromLinks, allItems) =
            await (loadedAttachments, loadedChildren, linksTo, linksFrom, loadedAllItems)

        attachments = Self.newestFirst(atts)
        if let contactRepository {
            contacts = await contactRepository.contacts(forTask: item.id)
            allContacts = await contactRepository.contacts()
        } else {
            contacts = []
            allContacts = []
        }
        children = kids
        var tagCounts: [String: (name: String, count: Int)] = [:]
        for other in allItems where other.id != item.id && !other.isDeleted {
            for tag in other.tags {
                tagCounts[tag.lowercased(), default: (tag, 0)].count += 1
            }
        }
        // "3 related tasks (same ticket …)": only for tasks not filed yet.
        let suggestions = RelatedTasks.suggest(
            for: TaskSearchRecord(item: item),
            among: allItems.map { TaskSearchRecord(item: $0) }
        )
        linkSuggestions = suggestions
        if item.kind == .task, item.parentId == nil {
            let strong = suggestions
                .filter { $0.isStrong && $0.item.parentId == nil }
            relatedHint = strong.isEmpty ? nil : RelatedHint(count: strong.count, reason: strong[0].reasons.first ?? "")
        } else {
            relatedHint = nil
        }
        knownTags = tagCounts.values
            .sorted { $0.count != $1.count ? $0.count > $1.count : $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            .map(\.name)
        linkCandidates = allItems
            .filter { $0.id != item.id && !$0.isDeleted }
            .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        availableProjects = linkCandidates
            .filter { $0.kind == .project }
            .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        actions = await actionRepository?.actions(for: item.id) ?? []

        let blockerLinks = toLinks.filter { $0.kind == .blocks }
        let blockingLinks = fromLinks.filter { $0.kind == .blocks }
        let relatedLinks = (toLinks + fromLinks).filter { $0.kind == .relatesTo }

        var referenced = Set<UUIDv7>()
        for link in blockerLinks { referenced.insert(link.fromId) }
        for link in blockingLinks { referenced.insert(link.toId) }
        for link in relatedLinks {
            referenced.insert(link.fromId)
            referenced.insert(link.toId)
        }
        if let parentId = item.parentId { referenced.insert(parentId) }
        referenced.remove(item.id)

        var byId: [UUIDv7: WorkItem] = [:]
        await withTaskGroup(of: (UUIDv7, WorkItem?).self) { group in
            for id in referenced {
                group.addTask { [repository] in (id, await repository.item(id)) }
            }
            for await (id, resolved) in group {
                if let resolved { byId[id] = resolved }
            }
        }

        var linkedNow: [UUIDv7: String] = [:]
        for link in relatedLinks { linkedNow[link.fromId == item.id ? link.toId : link.fromId] = "Related" }
        for link in blockingLinks { linkedNow[link.toId] = "Blocks" }
        for link in blockerLinks { linkedNow[link.fromId] = "Blocked by" }
        linkedAs = linkedNow

        blockers = blockerLinks.compactMap { byId[$0.fromId] }
        blockings = blockingLinks.compactMap { byId[$0.toId] }
        related = relatedLinks.compactMap { byId[$0.fromId] ?? byId[$0.toId] }
        parent = item.parentId.flatMap { byId[$0] }

        displayStatus = StatusDeriver().derive(stored: item.status, blockers: blockers)
        progress = await RollUpProgress(repository: repository).execute(item.id)
        if let activityRepository {
            activity = await activityRepository.events(for: item.id)
        }
        if let reminderRepository {
            reminder = await reminderRepository.reminder(for: item.id, kind: .task)
            reminderDate = reminder?.fireAt ?? defaultReminderDate(for: item)
        }
    }

    private func defaultReminderDate(for item: WorkItem) -> Date {
        let now = clock()
        let proposed = item.endAt.addingTimeInterval(-30 * 60)
        return proposed > now ? proposed : now.addingTimeInterval(15 * 60)
    }

    /// Sets (or replaces) this task's custom reminder and asks the app to
    /// reschedule notifications immediately.
    public func setReminder(at date: Date) async {
        guard let item, let reminderRepository else { return }
        guard date > clock() else {
            lastError = "Choose a reminder time in the future."
            return
        }
        do {
            let value = Reminder(
                id: reminder?.id ?? .new(),
                itemId: item.id,
                kind: .task,
                fireAt: date,
                createdAt: clock()
            )
            try await reminderRepository.save(value)
            reminder = value
            reminderDate = date
            lastSavedAt = clock()
            NotificationCenter.default.post(name: TodayFlowEvents.remindersChanged, object: nil)
        } catch {
            lastError = error.localizedDescription
        }
    }

    public func clearReminder() async {
        guard let reminder, let reminderRepository else { return }
        do {
            try await reminderRepository.delete(reminder.id)
            self.reminder = nil
            if let item { reminderDate = defaultReminderDate(for: item) }
            NotificationCenter.default.post(name: TodayFlowEvents.remindersChanged, object: nil)
        } catch {
            lastError = error.localizedDescription
        }
    }

    // MARK: Persistence

    /// Persists the edited fields (FR-22: inline edits commit on interaction).
    ///
    /// A no-op when nothing changed, so the view can call it on every
    /// interaction (title submit, date-picker change, focus loss) without
    /// bumping the version.
    /// Corrects the title, summary, and description in one pass. The AI is
    /// optional: failures leave every field untouched.
    public func correctDraftText() async {
        guard let corrector, !isCorrectingText else { return }
        let title = edit.title
        let summary = edit.summary
        let description = edit.descriptionMd
        guard !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return }

        isCorrectingText = true
        lastError = nil
        defer { isCorrectingText = false }
        do {
            async let correctedTitle: String = title.isEmpty
                ? title
                : corrector.correctText(title)
            async let correctedSummary: String = summary.isEmpty
                ? summary
                : corrector.correctText(summary)
            async let correctedDescription: String = description.isEmpty
                ? description
                : Self.correctNotes(description, createdAt: item?.createdAt ?? clock(), with: corrector)
            let (newTitle, newSummary, newDescription) = try await (
                correctedTitle,
                correctedSummary,
                correctedDescription
            )
            if !newTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                edit.title = newTitle
            }
            if !newSummary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                edit.summary = newSummary
            }
            if !newDescription.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                edit.descriptionMd = newDescription
            }
            await commit()
        } catch {
            lastError = error.localizedDescription
        }
    }

    public func addContact(_ contactId: UUIDv7) async {
        guard let item, let contactRepository else { return }
        do {
            try await contactRepository.addContact(contactId, toTask: item.id)
            contacts = await contactRepository.contacts(forTask: item.id)
        } catch {
            lastError = error.localizedDescription
        }
    }

    /// Creates a contact from the task detail (or links an existing one with
    /// the same email/phone) and immediately associates it with this task.
    @discardableResult
    public func createAndLinkContact(
        firstName: String,
        lastName: String = "",
        email: String = "",
        phone: String = ""
    ) async -> Contact? {
        guard let item, let contactRepository else { return nil }
        let first = firstName.trimmingCharacters(in: .whitespacesAndNewlines)
        let last = lastName.trimmingCharacters(in: .whitespacesAndNewlines)
        let mail = email.trimmingCharacters(in: .whitespacesAndNewlines)
        let number = phone.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !first.isEmpty || !last.isEmpty || !mail.isEmpty || !number.isEmpty
        else { return nil }

        do {
            let existing = await contactRepository.contacts()
            let emailKey = mail.lowercased()
            let phoneKey = number.filter(\.isNumber)
            if let match = existing.first(where: { candidate in
                (!emailKey.isEmpty && candidate.canonicalEmails.contains(emailKey))
                    || (!phoneKey.isEmpty
                        && candidate.canonicalPhones.contains(phoneKey))
            }) {
                try await contactRepository.addContact(match.id, toTask: item.id)
                contacts = await contactRepository.contacts(forTask: item.id)
                allContacts = await contactRepository.contacts()
                return match
            }

            let now = clock()
            let contact = Contact(
                firstName: first,
                lastName: last,
                emails: mail.isEmpty ? [] : [mail],
                phones: number.isEmpty ? [] : [number],
                source: "manual",
                createdAt: now,
                updatedAt: now,
                deviceId: deviceId
            )
            try await contactRepository.save(contact)
            try await contactRepository.addContact(contact.id, toTask: item.id)
            contacts = await contactRepository.contacts(forTask: item.id)
            allContacts = await contactRepository.contacts()
            return contact
        } catch {
            lastError = error.localizedDescription
            return nil
        }
    }

    public func removeContact(_ contactId: UUIDv7) async {
        guard let item, let contactRepository else { return }
        do {
            try await contactRepository.removeContact(contactId, fromTask: item.id)
            contacts = await contactRepository.contacts(forTask: item.id)
        } catch {
            lastError = error.localizedDescription
        }
    }

    /// Corrects each note on its own, so the time markers are never touched.
    private static func correctNotes(
        _ markdown: String, createdAt: Date, with corrector: any AIAssistant
    ) async throws -> String {
        guard markdown.contains("<!-- note ") else { return try await corrector.correctText(markdown) }
        var notes = DescriptionLog.notes(in: markdown, createdAt: createdAt)
        for index in notes.indices {
            let fixed = try await corrector.correctText(notes[index].text)
            if !fixed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { notes[index].text = fixed }
        }
        return DescriptionLog.markdown(for: notes)
    }

    /// True when the editable fields differ from what is stored.
    public var hasUnsavedChanges: Bool {
        guard let current = item else { return false }
        return Self.differs(edit, from: current)
    }

    private static func differs(_ edit: DetailEdit, from item: WorkItem) -> Bool {
        edit.title.trimmingCharacters(in: .whitespacesAndNewlines) != item.title
            || edit.descriptionMd != item.descriptionMd
            || edit.summary != item.summary
            || edit.startAt != item.startAt
            || edit.endAt != item.endAt
            || edit.estimatedMinutes != item.estimatedMinutes
    }

    /// Saves the editable fields. Saves run one after another, so a click on
    /// Save while an autosave is in flight is never dropped. Returns `true`
    /// only when the stored task matches what the user sees.
    @discardableResult
    public func commit() async -> Bool {
        let previous = saveChain
        let task = Task { @MainActor [weak self] () -> Bool in
            _ = await previous?.value
            guard let self else { return false }
            return await self.performCommit()
        }
        saveChain = task
        return await task.value
    }

    // MARK: Typed but not added

    private var editedNoteChange: (id: String, text: String)? {
        guard let id = drafts.editingNoteId,
              let note = notes.first(where: { $0.id == id }),
              note.text != drafts.editingNoteText
        else { return nil }
        return (id, drafts.editingNoteText)
    }

    /// What closing the window now would lose, one line each, for the
    /// "save before closing?" question. Empty when nothing is pending.
    public var pendingDraftSummary: [String] {
        var lines: [String] = []
        if !Self.isBlank(drafts.note) { lines.append("A note you typed but didn't add") }
        if editedNoteChange != nil { lines.append("A change to a note you didn't save") }
        if !Self.isBlank(drafts.checklistItem) { lines.append("A checklist step you typed but didn't add") }
        if !Self.isBlank(drafts.subtaskTitle), canAddChild { lines.append("A subtask you typed but didn't add") }
        return lines
    }

    public var hasPendingDrafts: Bool { !pendingDraftSummary.isEmpty }

    private static func isBlank(_ text: String) -> Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Throws away what was typed but not added. Saved edits are untouched.
    public func discardDrafts() {
        drafts = DetailDrafts()
    }

    /// Saves everything the window holds: the typed note, a note being
    /// edited, a typed checklist step and subtask, then the fields. Returns
    /// `true` only when all of it is stored. A step or subtask that could not
    /// be added stays in its field, with the error shown.
    @discardableResult
    public func commitIncludingDrafts() async -> Bool {
        if let change = editedNoteChange {
            drafts.editingNoteId = nil
            drafts.editingNoteText = ""
            await updateNote(change.id, text: change.text)
        } else if drafts.editingNoteId != nil {
            drafts.editingNoteId = nil
            drafts.editingNoteText = ""
        }
        if !Self.isBlank(drafts.note) {
            // Once the note is in the description it is an ordinary unsaved
            // edit: a failed save keeps it there, so it is never typed twice.
            let text = drafts.note
            drafts.note = ""
            await addNote(text)
        }
        if !Self.isBlank(drafts.checklistItem) {
            await addAction(drafts.checklistItem)
            guard lastError == nil else { return false }
            drafts.checklistItem = ""
        }
        if !Self.isBlank(drafts.subtaskTitle), canAddChild {
            await addChild(title: drafts.subtaskTitle)
            guard lastError == nil else { return false }
            drafts.subtaskTitle = ""
        }
        return await commit()
    }

    /// Save button: saves, then asks the host to close the window. Stays open
    /// (with the error shown) when the save fails. A note the user typed but
    /// forgot to add is saved with the rest.
    public func saveAndClose() async {
        if await commitIncludingDrafts() {
            onSavedAndClosed?("Saved")
        }
    }

    // The other bottom buttons: save, do the action, then close. Like Save,
    // they leave the window open (with the error shown) when anything fails.

    public func completeAndClose() async {
        guard await commitIncludingDrafts(), await complete() else { return }
        onSavedAndClosed?("Completed")
    }

    public func reopenAndClose() async {
        guard await commitIncludingDrafts(), await setStatus(.todo) else { return }
        onSavedAndClosed?("Reopened")
    }

    public func moveToTomorrowAndClose() async {
        guard await commitIncludingDrafts(), await moveToTomorrow() else { return }
        onSavedAndClosed?("Moved to tomorrow")
    }

    public func dismissError() {
        lastError = nil
    }

    private func performCommit() async -> Bool {
        guard let current = item else {
            lastError = "This task couldn't be found, so it can't be saved. It may have been deleted."
            return false
        }

        let trimmed = edit.title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            lastError = "Title can't be empty."
            return false
        }

        // A task is never due at or before its start. Only a date the user
        // just changed is corrected; older stored dates are left alone.
        if edit.startAt != current.startAt || edit.endAt != current.endAt {
            let due = TaskSchedule.dueAfterStart(start: edit.startAt, due: edit.endAt)
            if due != edit.endAt { edit.endAt = due }
        }

        guard Self.differs(edit, from: current) else {
            if lastError?.hasPrefix(Self.saveFailurePrefix) == true { lastError = nil }
            return true
        }

        isSaving = true
        defer { isSaving = false }

        let now = clock()
        var updated = current
        updated.title = trimmed
        updated.descriptionMd = edit.descriptionMd
        updated.summary = edit.summary
        updated.startAt = edit.startAt
        updated.endAt = edit.endAt
        updated.estimatedMinutes = edit.estimatedMinutes
        updated = updated.touching(now)
        updated.deviceId = deviceId

        // Other actions (priority, tags, …) save from `item`; point it at the
        // edited copy now so they cannot write the old text over this save.
        item = updated

        // A busy database is the usual cause of a failed write; retry briefly.
        var failure: (any Error)?
        for attempt in 0..<3 {
            do {
                try await repository.save(updated)
                failure = nil
                break
            } catch {
                failure = error
                Diagnostics.log("detail", "save attempt \(attempt + 1) failed: \(error)")
                try? await Task.sleep(for: .milliseconds(150 * (attempt + 1)))
            }
        }
        if let failure {
            if item == updated { item = current }
            lastError = "\(Self.saveFailurePrefix) \(failure.localizedDescription) "
                + "Your edits are still here. Try Save again."
            return false
        }

        // Read the row back so "Saved" is never shown for a write that did not land.
        guard let stored = await repository.item(itemId) else {
            lastError = "\(Self.saveFailurePrefix) The task is no longer in the database. "
                + "It may have been deleted."
            return false
        }
        let verified = stored.title == updated.title
            && stored.descriptionMd == updated.descriptionMd
            && stored.summary == updated.summary
            && abs(stored.startAt.timeIntervalSince(updated.startAt)) < 1
            && abs(stored.endAt.timeIntervalSince(updated.endAt)) < 1
            && stored.estimatedMinutes == updated.estimatedMinutes
        guard verified else {
            item = stored
            lastError = "\(Self.saveFailurePrefix) The saved copy doesn't match your edits. "
                + "Your edits are still here. Try Save again."
            return false
        }

        item = stored
        if lastError?.hasPrefix(Self.saveFailurePrefix) == true || lastError == "Title can't be empty." {
            lastError = nil
        }
        lastSavedAt = now
        await reloadRelated()
        return true
    }

    static let saveFailurePrefix = "Couldn't save your changes."

    // MARK: Actions

    /// Completes the item (FR-14). Refuses while a prerequisite is open
    /// unless `force` is set (the "override with a confirmation" path).
    @discardableResult
    public func complete(force: Bool = false) async -> Bool {
        await commit()
        guard let item = item, !isSaving else { return false }

        isSaving = true
        defer { isSaving = false }
        lastError = nil

        do {
            let updated = try await CompleteTask(
                repository: repository,
                linkRepository: linkRepository,
                deviceId: deviceId
            ).execute(item.id, at: clock(), force: force)
            self.item = updated
            status = updated.status
            lastSavedAt = clock()
            await reloadRelated()
            return true
        } catch CompleteTask.Error.blocked {
            let names = blockers.map(\.title).joined(separator: ", ")
            lastError = names.isEmpty ? "This item is blocked." : "Blocked by: \(names)"
        } catch {
            lastError = error.localizedDescription
        }
        return false
    }

    /// Changes the stored status (FR-20 status pill). `.done` routes through
    /// `CompleteTask` so the blocker guard applies; `.blocked` is derived and
    /// never stored, so it is ignored.
    @discardableResult
    public func setStatus(_ newStatus: Status) async -> Bool {
        await commit()
        guard let item = item, !isSaving else { return false }
        guard newStatus != .blocked, newStatus != item.status else { return false }

        isSaving = true
        defer { isSaving = false }
        lastError = nil

        do {
            let updated: WorkItem
            if newStatus == .done {
                updated = try await CompleteTask(
                    repository: repository,
                    linkRepository: linkRepository,
                    deviceId: deviceId
                ).execute(item.id, at: clock())
            } else {
                updated = try await SetStatus(repository: repository, deviceId: deviceId)
                    .execute(item.id, to: newStatus, at: clock())
            }
            self.item = updated
            status = updated.status
            lastSavedAt = clock()
            await reloadRelated()
            return true
        } catch CompleteTask.Error.blocked {
            let names = blockers.map(\.title).joined(separator: ", ")
            lastError = names.isEmpty ? "This item is blocked." : "Blocked by: \(names)"
        } catch {
            lastError = error.localizedDescription
        }
        return false
    }

    /// Changes the priority (FR-20 priority pill).
    public func setPriority(_ priority: Priority) async {
        await commit()
        guard let item = item, !isSaving else { return }
        guard priority != item.priority else { return }

        isSaving = true
        defer { isSaving = false }
        lastError = nil

        do {
            let updated = try await SetPriority(repository: repository, deviceId: deviceId)
                .execute(item.id, to: priority, at: clock())
            self.item = updated
            lastSavedAt = clock()
        } catch {
            lastError = error.localizedDescription
        }
    }

    /// Moves the due time to the next working day's EOB (FR-42/43).
    @discardableResult
    public func moveToTomorrow() async -> Bool {
        await commit()
        guard let item = item, !isSaving else { return false }

        isSaving = true
        defer { isSaving = false }
        lastError = nil

        do {
            let updated = try await MoveToTomorrow(
                repository: repository,
                calendar: calendar,
                deviceId: deviceId
            ).execute(item.id, at: clock())
            self.item = updated
            isApplying = true
            edit.endAt = updated.endAt
            isApplying = false
            lastSavedAt = clock()
            await reloadRelated()
            return true
        } catch {
            lastError = error.localizedDescription
        }
        return false
    }

    /// Soft-deletes the item (FR-32), reconnecting any dependency chain it
    /// sat in the middle of, then asks the host to close the window.
    public func delete() async {
        await commit()
        guard let item = item, !isSaving else { return }

        isSaving = true
        defer { isSaving = false }
        lastError = nil

        do {
            deletedTask = try await DeleteTask(
                itemRepository: repository,
                linkRepository: linkRepository,
                deviceId: deviceId
            ).executeUndoably(item.id, at: clock())
            self.item = nil
            isDeleted = true
            onClosed?()
        } catch {
            lastError = error.localizedDescription
        }
    }

    // MARK: Links (driver.md FR-30)

    /// Reloads the tasks the "Add link" picker offers, so tasks made after this
    /// window opened (or on another device) can be found.
    public func refreshLinkCandidates() async {
        guard let item else { return }
        let allItems = await repository.allItems()
        linkCandidates = allItems
            .filter { $0.id != item.id && !$0.isDeleted }
            .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        linkSuggestions = RelatedTasks.suggest(
            for: TaskSearchRecord(item: item),
            among: allItems.map { TaskSearchRecord(item: $0) }
        )
    }

    /// Rows for the "Add link" picker: type-ahead search, status filter,
    /// already-linked and likely-duplicate marks (`LinkPicker`).
    public func linkPickerRows(query: String, filter: LinkPickerStatusFilter) -> [LinkPickerRow] {
        guard let item else { return [] }
        return LinkPicker.rows(
            for: item,
            candidates: linkCandidates,
            linked: linkedAs,
            suggestions: linkSuggestions,
            query: query,
            filter: filter
        )
    }

    /// Adds a `.blocks` or `.relatesTo` link through the Core use case, which
    /// enforces the linked-list shape and rejects cycles.
    public func addLink(to otherId: UUIDv7, kind: ItemLink.Kind) async {
        guard let item, otherId != item.id else { return }
        lastError = nil
        do {
            let from = kind == .blocks ? otherId : item.id
            let to = kind == .blocks ? item.id : otherId
            try await LinkTasks(
                linkRepository: linkRepository,
                itemRepository: repository,
                deviceId: deviceId
            ).execute(from: from, to: to, kind: kind, at: clock())
            lastSavedAt = clock()
            await reloadRelated()
        } catch LinkTasks.Error.wouldCreateLoop {
            lastError = "This would create a loop."
        } catch LinkTasks.Error.chainFull {
            lastError = "One of these tasks already has a chain neighbour."
        } catch LinkTasks.Error.duplicate {
            lastError = "These tasks are already linked."
        } catch {
            lastError = error.localizedDescription
        }
    }

    // MARK: AI breakdown (driver.md §8)

    /// Asks the AI for a set of subtasks. The result is shown for approval and
    /// thrown away if the user dismisses it.
    public func requestBreakdown() async {
        guard let assistant, let item, !isSuggestingSubtasks else { return }
        isSuggestingSubtasks = true
        defer { isSuggestingSubtasks = false }
        lastError = nil

        do {
            subtaskSuggestions = try await assistant.breakDown(item)
        } catch {
            subtaskSuggestions = []
            lastError = error.localizedDescription
        }
    }

    /// Creates the chosen suggestions as children of the current item. Existing
    /// items are untouched; AI output still requires this explicit approval.
    public func addSubtasks(_ suggestions: [SubtaskSuggestion]) async {
        guard let item, !suggestions.isEmpty, !isSaving else { return }
        isSaving = true
        defer { isSaving = false }
        lastError = nil

        let kind: WorkItem.Kind
        let parentId: UUIDv7?
        switch item.kind {
        case .epic:
            kind = .project
            parentId = item.id
        case .project:
            kind = .task
            parentId = item.id
        case .task:
            kind = .subtask
            parentId = item.id
        case .subtask:
            kind = .subtask
            parentId = item.parentId
        }

        let create = CreateTask(
            repository: repository,
            calendar: calendar,
            deviceId: deviceId
        )
        do {
            for suggestion in suggestions {
                var description = suggestion.details
                if let minutes = suggestion.estimatedMinutes {
                    description += description.isEmpty ? "" : "\n\n"
                    description += "Estimated: \(minutes) min"
                }
                try await create.execute(
                    CreateTask.Input(
                        kind: kind,
                        // An AI step can run long; a refused title would
                        // stop the rest of the list from being added.
                        title: SmartTitle.fitted(suggestion.title),
                        descriptionMd: description,
                        parentId: parentId,
                        startAt: clock(),
                        priority: item.priority
                    )
                )
            }
            subtaskSuggestions = []
            lastSavedAt = clock()
            await reloadRelated()
        } catch {
            lastError = error.localizedDescription
        }
    }

    /// Closes the suggestion list without creating anything.
    public func dismissSubtaskSuggestions() {
        subtaskSuggestions = []
    }

    // MARK: Manual children

    /// True when this item can own a child in the hierarchy.
    public var canAddChild: Bool {
        guard let item else { return false }
        return item.kind != .subtask
    }

    /// Placeholder for the manual child field.
    public var addChildPlaceholder: String {
        switch item?.kind {
        case .epic: return "Add a project"
        case .project: return "Add a task"
        case .task: return "Add a subtask"
        default: return ""
        }
    }

    /// Creates one child with the next allowed kind (epic → project,
    /// project → task, task → subtask).
    public func addChild(title: String) async {
        guard let item, canAddChild, !isSaving else { return }
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        let childKind: WorkItem.Kind
        switch item.kind {
        case .epic: childKind = .project
        case .project: childKind = .task
        case .task: childKind = .subtask
        case .subtask: return
        }

        isSaving = true
        defer { isSaving = false }
        lastError = nil
        do {
            try await CreateTask(
                repository: repository,
                calendar: calendar,
                deviceId: deviceId
            ).execute(
                CreateTask.Input(
                    kind: childKind,
                    title: trimmed,
                    parentId: item.id,
                    startAt: clock(),
                    priority: item.priority
                )
            )
            await reloadRelated()
            lastSavedAt = clock()
        } catch {
            lastError = error.localizedDescription
        }
    }

    // MARK: Actions

    public func addAction(_ text: String) async {
        guard let item, let actionRepository, !isSaving else { return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        isSaving = true
        defer { isSaving = false }
        lastError = nil
        let nextOrder = (actions.map(\.sortOrder).max() ?? -1) + 1
        let action = ActionItem(
            itemId: item.id,
            text: trimmed,
            sortOrder: nextOrder,
            createdAt: clock(),
            deviceId: deviceId
        )
        do {
            try await actionRepository.save(action)
            actions = await actionRepository.actions(for: item.id)
            lastSavedAt = clock()
        } catch {
            lastError = error.localizedDescription
        }
    }

    /// Adds several items at once (picked from suggested to-dos), after the
    /// existing ones and skipping any already on the list.
    public func addActions(_ texts: [String]) async {
        guard let item, let actionRepository, !isSaving else { return }
        let new = TodoExtractor.clean(texts, existing: actions.map(\.text))
        guard !new.isEmpty else { return }
        isSaving = true
        defer { isSaving = false }
        lastError = nil
        var order = (actions.map(\.sortOrder).max() ?? -1) + 1
        do {
            for text in new {
                try await actionRepository.save(ActionItem(
                    itemId: item.id, text: text, sortOrder: order, createdAt: clock(), deviceId: deviceId
                ))
                order += 1
            }
            actions = await actionRepository.actions(for: item.id)
            lastSavedAt = clock()
        } catch {
            lastError = error.localizedDescription
        }
    }

    public func toggleAction(_ action: ActionItem) async {
        guard let item, let actionRepository, !isSaving else { return }
        isSaving = true
        defer { isSaving = false }
        lastError = nil
        var updated = action
        updated.isDone.toggle()
        updated.version += 1
        updated.deviceId = deviceId
        do {
            try await actionRepository.save(updated)
            actions = await actionRepository.actions(for: item.id)
            lastSavedAt = clock()
        } catch {
            lastError = error.localizedDescription
        }
    }

    public func deleteAction(_ action: ActionItem) async {
        guard let item, let actionRepository, !isSaving else { return }
        isSaving = true
        defer { isSaving = false }
        lastError = nil
        do {
            try await actionRepository.delete(action.id)
            actions = await actionRepository.actions(for: item.id)
            lastSavedAt = clock()
        } catch {
            lastError = error.localizedDescription
        }
    }

    // MARK: Recurrence

    public var recurrence: Recurrence? { item?.recurrence }

    public func setRecurrence(_ recurrence: Recurrence?) async {
        await commit()
        guard var item, !isSaving, item.recurrence != recurrence else { return }
        isSaving = true
        defer { isSaving = false }
        lastError = nil
        item.recurrence = recurrence
        item = item.touching(clock())
        item.deviceId = deviceId
        do {
            try await repository.save(item)
            self.item = item
            lastSavedAt = clock()
        } catch {
            lastError = error.localizedDescription
        }
    }

    // MARK: Project assignment

    /// Moves the current task under a project, or to the top level when `nil`.
    public func setProject(_ projectId: UUIDv7?) async {
        await commit()
        guard let item, item.kind == .task, !isSaving else { return }
        isSaving = true
        defer { isSaving = false }
        lastError = nil
        do {
            try await ReorderTask(
                repository: repository,
                deviceId: deviceId
            ).execute(
                item.id,
                newParentId: projectId,
                toTopLevel: projectId == nil,
                at: clock()
            )
            await load()
        } catch {
            lastError = error.localizedDescription
        }
    }

    /// Creates a top-level project and assigns the current task to it.
    @discardableResult
    public func createProjectAndAssign(named title: String) async -> WorkItem? {
        await commit()
        guard let item, item.kind == .task, !isSaving else { return nil }
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        isSaving = true
        defer { isSaving = false }
        lastError = nil
        do {
            let project = try await CreateTask(
                repository: repository,
                calendar: calendar,
                deviceId: deviceId
            ).execute(
                CreateTask.Input(
                    kind: .project,
                    title: trimmed,
                    startAt: clock(),
                    priority: item.priority
                )
            )
            try await ReorderTask(
                repository: repository,
                deviceId: deviceId
            ).execute(
                item.id,
                newParentId: project.id,
                at: clock()
            )
            await load()
            lastSavedAt = clock()
            return project
        } catch {
            lastError = error.localizedDescription
            return nil
        }
    }

    // MARK: Tags

    /// Adds one tag, or several separated by commas.
    public func addTag(_ text: String) async {
        guard let item else { return }
        let added = TagName.parse(text)
        guard !added.isEmpty else { return }
        let updated = TagName.normalize(item.tags + added)
        guard updated.count != item.tags.count else {
            if item.tags.count >= TagName.maximumCount {
                lastError = "A task can have up to \(TagName.maximumCount) tags. Remove one to add another."
            }
            return
        }
        await saveTags(updated)
    }

    /// Changes a tag in place. Empty text removes it; a name the task
    /// already has merges the two.
    public func renameTag(_ tag: String, to text: String) async {
        guard let item, let index = item.tags.firstIndex(of: tag) else { return }
        var tags = item.tags
        let renamed = TagName.normalize([text]).first
        if let renamed {
            tags[index] = renamed
        } else {
            tags.remove(at: index)
        }
        let updated = TagName.normalize(tags)
        guard updated != item.tags else { return }
        await saveTags(updated)
    }

    /// Tags used on other tasks, most used first, that this task does not
    /// have yet and that contain `text`.
    public func tagSuggestions(matching text: String, limit: Int = 8) -> [String] {
        let own = Set((item?.tags ?? []).map { $0.lowercased() })
        let query = text.trimmingCharacters(in: .whitespaces).lowercased()
        return knownTags
            .filter { !own.contains($0.lowercased()) }
            .filter { query.isEmpty || $0.lowercased().contains(query) }
            .prefix(limit)
            .map { $0 }
    }

    private func saveTags(_ tags: [String]) async {
        guard var item else { return }
        item.tags = tags
        item = item.touching(clock())
        item.deviceId = deviceId
        do {
            try await repository.save(item)
            self.item = item
            lastError = nil
            lastSavedAt = clock()
            await reloadRelated()
        } catch {
            lastError = error.localizedDescription
        }
    }

    public func removeTag(_ tag: String) async {
        guard var item, item.tags.contains(tag) else { return }
        item.tags.removeAll { $0 == tag }
        item = item.touching(clock())
        item.deviceId = deviceId
        do {
            try await repository.save(item)
            self.item = item
            lastSavedAt = clock()
            await reloadRelated()
        } catch {
            lastError = error.localizedDescription
        }
    }

    /// Saves a user description for one attached object.
    public func updateAttachmentNote(_ id: UUIDv7, note: String) async {
        guard let index = attachments.firstIndex(where: { $0.id == id })
        else { return }
        var attachment = attachments[index]
        let trimmed = note.trimmingCharacters(in: .whitespacesAndNewlines)
        let newNote: String? = trimmed.isEmpty ? nil : trimmed
        guard newNote != attachment.note else { return }
        attachment.note = newNote
        do {
            try await attachmentRepository.save(attachment)
            attachments[index] = attachment
            lastSavedAt = clock()
        } catch {
            lastError = error.localizedDescription
        }
    }

    /// Renames an attachment (its label in the list). The file itself is not
    /// renamed. An empty name is ignored.
    public func renameAttachment(_ id: UUIDv7, to name: String) async {
        guard let index = attachments.firstIndex(where: { $0.id == id }) else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            lastError = "An attachment name can't be empty."
            return
        }
        var attachment = attachments[index]
        guard trimmed != attachment.displayName else { return }
        attachment.displayName = trimmed
        attachment.version += 1
        do {
            try await attachmentRepository.save(attachment)
            attachments[index] = attachment
            lastSavedAt = clock()
        } catch {
            lastError = "Couldn't rename the attachment: \(error.localizedDescription)"
        }
    }

    /// Attachments are listed by the date they were added, newest first.
    static func newestFirst(_ attachments: [Attachment]) -> [Attachment] {
        attachments.sorted {
            if $0.createdAt != $1.createdAt { return $0.createdAt > $1.createdAt }
            return $0.id.uuid.uuidString > $1.id.uuid.uuidString
        }
    }

    /// Removes an attachment from the item.
    public func removeAttachment(_ id: UUIDv7) async {
        guard let item = item else { return }
        do {
            try await attachmentRepository.delete(id)
            attachments = Self.newestFirst(await attachmentRepository.attachments(for: item.id))
        } catch {
            lastError = error.localizedDescription
        }
    }

    // MARK: Date shortcuts (FR-22)

    /// Applies a compact date shortcut to the due time, then persists it.
    public func applyDateShortcut(_ shortcut: DateShortcut) async {
        guard item != nil else { return }

        let now = clock()
        let cal = calendar.calendar
        switch shortcut {
        case .todayEOB:
            edit.endAt = calendar.endOfBusiness(for: now)
        case .tomorrowEOB:
            if let tomorrow = cal.date(byAdding: .day, value: 1, to: now) {
                edit.endAt = calendar.endOfBusiness(for: tomorrow)
            }
        case .plusOneHour:
            edit.endAt = edit.endAt.addingTimeInterval(3600)
        case .nextMonday:
            // The next Monday strictly after `now` (a Monday "now" means the
            // following week), at the business start.
            let weekday = cal.component(.weekday, from: now)
            var daysAhead = (2 - weekday + 7) % 7
            if daysAhead == 0 { daysAhead = 7 }
            if let monday = cal.date(byAdding: .day, value: daysAhead, to: now) {
                edit.endAt = calendar.startOfBusiness(for: monday)
            }
        }

        await commit()
    }

    // MARK: Description notes

    /// The description as time-stamped notes, newest first.
    public var notes: [DescriptionLog.Note] {
        DescriptionLog.notes(in: edit.descriptionMd, createdAt: item?.createdAt ?? clock())
    }

    /// Adds a note stamped now and saves. A date in the note ("by Friday")
    /// still sets the task's dates, as typing in the description did.
    public func addNote(_ text: String) async {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let now = clock()
        setDescriptionQuietly(DescriptionLog.adding(
            text, at: now, to: edit.descriptionMd, createdAt: item?.createdAt ?? now
        ))
        let parser = ParseNaturalLanguageDates(calendar: calendar.calendar, workCalendar: calendar)
        if parser.parse(edit.title, at: now).isEmpty, let hit = parser.parse(text, at: now).first {
            edit.startAt = hit.start
            edit.endAt = hit.end
        }
        await commit()
    }

    /// Changes a note's text; it keeps its time. Empty text deletes it.
    public func updateNote(_ id: String, text: String) async {
        setDescriptionQuietly(DescriptionLog.updating(
            id, to: text, in: edit.descriptionMd, createdAt: item?.createdAt ?? clock()
        ))
        await commit()
    }

    public func deleteNote(_ id: String) async {
        setDescriptionQuietly(DescriptionLog.removing(
            id, from: edit.descriptionMd, createdAt: item?.createdAt ?? clock()
        ))
        await commit()
    }

    /// Changes the description without re-reading dates from old notes.
    private func setDescriptionQuietly(_ markdown: String) {
        isApplying = true
        edit.descriptionMd = markdown
        isApplying = false
    }

    // MARK: Natural-language dates

    /// Re-resolves NL dates after a title/description keystroke (FR-05): the
    /// title first, then the description; manual dates survive when no
    /// expression is found. Mirrors `CaptureViewModel.reparseDates`.
    private func reparseDates() {
        let now = clock()
        let parser = ParseNaturalLanguageDates(calendar: calendar.calendar, workCalendar: calendar)
        if let hit = parser.parse(edit.title, at: now).first {
            edit.startAt = hit.start
            edit.endAt = hit.end
        } else if let hit = parser.parse(DescriptionLog.plainText(edit.descriptionMd), at: now).first {
            edit.startAt = hit.start
            edit.endAt = hit.end
        }
    }
}
