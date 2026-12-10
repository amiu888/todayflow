import Foundation
import Testing
import TodayFlowCore
import TodayFlowFeatures
import TodayFlowRecognition

// MARK: - Deterministic clock / calendar

/// All date math in these tests is UTC.
private let testCalendar: Calendar = {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "UTC")!
    return calendar
}()

/// Fixed "now": Tuesday 2026-11-03, 10:00 UTC.
/// WorkCalendar is 09:00–17:00 Mon–Fri, so EOB is 17:00 UTC the same day.
private let testNow: Date = {
    testCalendar.date(
        from: DateComponents(year: 2026, month: 11, day: 3, hour: 10, minute: 0, second: 0)
    )!
}()

/// Builds a UTC date for the assertions.
private func date(
    _ year: Int, _ month: Int, _ day: Int,
    hour: Int, minute: Int = 0, second: Int = 0
) -> Date {
    testCalendar.date(
        from: DateComponents(
            year: year, month: month, day: day,
            hour: hour, minute: minute, second: second
        )
    )!
}

// MARK: - Fakes

/// `FileAccess` stub. Succeeds by default; `fail = true` makes every mutating
/// call throw, and `bookmarkData` is what `securityScopedBookmark` returns.
private struct FakeFileAccess: FileAccess {
    var fail = false
    var bookmarkData: Data? = Data([0x42])

    func isDirectory(_ url: URL) -> Bool? { nil }
    func size(of url: URL) -> Int64? { nil }
    func modificationDate(of url: URL) -> Date? { nil }

    func copy(from source: URL, to destination: URL) throws {
        if fail { throw CopyError() }
    }

    func write(_ data: Data, to url: URL) throws {
        if fail { throw CopyError() }
    }

    func securityScopedBookmark(for url: URL) -> Data? {
        fail ? nil : bookmarkData
    }

    func url(fromSecurityScopedBookmark data: Data) -> URL? { nil }

    func createDirectory(_ url: URL) throws {
        if fail { throw CopyError() }
    }

    struct CopyError: Error {}
}

/// Records the ids passed to the VM's `onSaved` callback.
@MainActor
private final class SavedLog {
    private(set) var ids: [UUIDv7] = []
    func record(_ id: UUIDv7) { ids.append(id) }
}

/// Records calls to the VM's `onCancel` callback.
@MainActor
private final class CancelLog {
    private(set) var count = 0
    func record() { count += 1 }
}

// MARK: - Fixture

@MainActor
private struct Fixture {
    let repository = InMemoryWorkItemRepository()
    let attachmentRepository = InMemoryAttachmentRepository()
    let contactRepository = InMemoryContactRepository()
    let fileAccess = FakeFileAccess()
    let calendar = WorkCalendar(calendar: testCalendar)
    let now = testNow
    let vm: CaptureViewModel

    init(
        onSaved: (@MainActor (UUIDv7) -> Void)? = nil,
        onCancel: (@MainActor () -> Void)? = nil
    ) {
        let materializer = Materializer(
            fileAccess: fileAccess,
            attachmentsDirectory: URL(fileURLWithPath: "/tmp/todayflow-test-attachments")
        )
        self.vm = CaptureViewModel(
            repository: repository,
            attachmentRepository: attachmentRepository,
            contactRepository: contactRepository,
            materializer: materializer,
            calendar: calendar,
            clock: { testNow },
            onSaved: onSaved,
            onCancel: onCancel
        )
    }
}

// MARK: - Parent picker

@Test @MainActor
func loadParents_listsProjectsInDisplayOrder() async {
    let f = Fixture()
    let epic = WorkItem(kind: .epic, title: "Epic", displayOrder: "a")
    let first = WorkItem(kind: .project, title: "First", displayOrder: "b")
    let second = WorkItem(kind: .project, title: "Second", displayOrder: "c")
    let task = WorkItem(title: "Task", displayOrder: "d")
    for item in [epic, second, first, task] {
        await f.repository.seed(item)
    }

    await f.vm.loadParents()

    #expect(f.vm.parents.map(\.title) == ["First", "Second"])
    #expect(f.vm.parents.map(\.id) == [first.id, second.id])
}

// MARK: - prepare

@Test @MainActor
func prepare_buildsDraftFromRecognizedObjects() {
    let f = Fixture()
    f.vm.prepare(
        dropped: [DroppedObject(fileURL: URL(fileURLWithPath: "/tmp/contract.pdf"))],
        recognized: [
            RecognizedObject(
                type: .file,
                uti: "com.adobe.pdf",
                displayName: "contract.pdf",
                suggestedTitle: "Review contract"
            )
        ]
    )

    #expect(f.vm.draft.title == "Review contract")
    #expect(f.vm.draft.objects.count == 1)
    // No date expression: the task starts when it is created (10:00).
    #expect(f.vm.draft.startAt == testNow) // created Tue 10:00
    #expect(f.vm.draft.endAt == date(2026, 11, 3, hour: 17)) // Tue 17:00 EOB
    #expect(f.vm.lastError == nil)
    #expect(f.vm.savedItem == nil)
    #expect(!f.vm.isSaving)
}

@Test @MainActor
func prepare_withSuggestedTitleContainingDate_setsDates() {
    let f = Fixture()
    f.vm.prepare(
        dropped: [],
        recognized: [
            RecognizedObject(type: .text, displayName: "Note", suggestedTitle: "Ship it in two days")
        ]
    )

    #expect(f.vm.draft.title == "Ship it in two days")
    // Tuesday + 2 days = Thursday; a date-only match resolves to the business
    // start, with the due time at that day's EOB.
    #expect(f.vm.draft.startAt == date(2026, 11, 5, hour: 9))
    #expect(f.vm.draft.endAt == date(2026, 11, 5, hour: 17))
}

// MARK: - save

@Test @MainActor
func save_createsItemAndAttachment() async {
    let saved = SavedLog()
    let f = Fixture(onSaved: { saved.record($0) })
    f.vm.prepare(
        dropped: [
            DroppedObject(
                fileURL: URL(fileURLWithPath: "/tmp/contract.pdf"),
                isFilePromise: true
            )
        ],
        recognized: [
            RecognizedObject(
                type: .file,
                uti: "com.adobe.pdf",
                displayName: "contract.pdf",
                suggestedTitle: "Review contract"
            )
        ]
    )

    await f.vm.save()

    #expect(f.vm.lastError == nil)
    #expect(f.vm.savedItem != nil)
    guard let item = f.vm.savedItem else { return }
    #expect(item.title == "Review contract")
    #expect(item.startAt == testNow)
    #expect(item.endAt == date(2026, 11, 3, hour: 17))
    #expect(saved.ids == [item.id])
    #expect(item.recurrence == nil)
    #expect(await f.repository.item(item.id) != nil)

    let attachments = await f.attachmentRepository.attachments(for: item.id)
    #expect(attachments.count == 1)
    if let attachment = attachments.first {
        #expect(attachment.itemId == item.id)
        #expect(attachment.kind == .file)
        #expect(attachment.displayName == "contract.pdf")
        #expect(attachment.uti == "com.adobe.pdf")
        // The file promise is copied into the container; the materializer
        // returns early for promises, so no security-scoped bookmark is kept.
        #expect(attachment.localCopyPath != nil)
        #expect(attachment.reference == attachment.localCopyPath)
        #expect(attachment.bookmark == nil)
        #expect(attachment.deviceId == "local")
        #expect(attachment.createdAt == f.now)
    }
}

@Test @MainActor
func emptyCapture_startsWithAnEmptyTitleAndCannotSave() async {
    let f = Fixture()
    f.vm.prepare(dropped: [], recognized: [])

    #expect(f.vm.draft.title.isEmpty)

    await f.vm.save()

    #expect(f.vm.savedItem == nil)
    #expect(f.vm.lastError != nil)
}

@Test @MainActor
func save_withNoObjects_createsItemOnly() async {
    let f = Fixture()
    f.vm.prepare(dropped: [], recognized: [])
    f.vm.draft.title = "New task"

    await f.vm.save()

    #expect(f.vm.lastError == nil)
    #expect(f.vm.savedItem?.title == "New task")
    #expect(await f.attachmentRepository.all.isEmpty)
}

@Test @MainActor
func save_persistsTags() async {
    let f = Fixture()
    f.vm.prepare(dropped: [], recognized: [])
    f.vm.draft.title = "Tagged task"
    f.vm.draft.tags = ["launch", "Q4"]

    await f.vm.save()

    #expect(f.vm.lastError == nil)
    #expect(f.vm.savedItem?.tags == ["launch", "Q4"])
}

@Test @MainActor
func save_withoutAnyAIConfiguration_stillCreatesTheTask() async {
    let f = Fixture()
    // CaptureViewModel starts with no assistant and no email summarizer when
    // AI is off; saving must not depend on either.
    #expect(f.vm.assistant == nil)
    #expect(f.vm.emailSummarizer == nil)
    f.vm.prepare(dropped: [], recognized: [])
    f.vm.draft.title = "Offline task"

    await f.vm.save()

    #expect(f.vm.lastError == nil)
    #expect(f.vm.savedItem?.title == "Offline task")
    #expect(await f.repository.item(f.vm.savedItem?.id ?? UUIDv7.new()) != nil)
}

@Test @MainActor
func save_withEmptyTitle_failsCleanly() async {
    let saved = SavedLog()
    let f = Fixture(onSaved: { saved.record($0) })
    f.vm.prepare(
        dropped: [DroppedObject(fileURL: URL(fileURLWithPath: "/tmp/contract.pdf"))],
        recognized: [
            RecognizedObject(type: .file, displayName: "contract.pdf", suggestedTitle: "Review contract")
        ]
    )
    f.vm.draft.title = "   "

    await f.vm.save()

    #expect(f.vm.savedItem == nil)
    #expect(f.vm.lastError != nil)
    #expect(await f.repository.allItemsIncludingDeleted.isEmpty)
    #expect(saved.ids.isEmpty)
}

@Test @MainActor
func save_persistsParentId() async throws {
    let f = Fixture()
    let project = try await CreateTask(
        repository: f.repository,
        calendar: f.calendar
    ).execute(.init(kind: .project, title: "Website"))

    f.vm.prepare(dropped: [], recognized: [])
    f.vm.draft.title = "Landing page"
    f.vm.draft.parentId = project.id

    await f.vm.save()

    #expect(f.vm.savedItem?.parentId == project.id)
    #expect(await f.repository.item(project.id) != nil)
}

@Test @MainActor
func save_withTwoObjects_createsTwoAttachments() async {
    let f = Fixture()
    f.vm.prepare(
        dropped: [
            DroppedObject(fileURL: URL(fileURLWithPath: "/tmp/a.pdf")),
            DroppedObject(fileURL: URL(fileURLWithPath: "/tmp/b.pdf"))
        ],
        recognized: [
            RecognizedObject(type: .file, displayName: "a.pdf", suggestedTitle: "Read a"),
            RecognizedObject(type: .file, displayName: "b.pdf")
        ]
    )

    await f.vm.save()

    guard let item = f.vm.savedItem else {
        Issue.record("save failed: \(String(describing: f.vm.lastError))")
        return
    }
    let attachments = await f.attachmentRepository.attachments(for: item.id)
    #expect(attachments.count == 2)
    // Dictionary storage does not guarantee order — compare as a set.
    #expect(Set(attachments.map(\.displayName)) == ["a.pdf", "b.pdf"])
    #expect(attachments.allSatisfy { $0.itemId == item.id })
    #expect(attachments.allSatisfy { $0.bookmark == Data([0x42]) })
    #expect(Set(attachments.map(\.id)).count == 2)
}

// MARK: - removeObject

@Test @MainActor
func removeObject_keepsDropsAligned() async {
    let f = Fixture()
    f.vm.prepare(
        dropped: [
            DroppedObject(fileURL: URL(fileURLWithPath: "/tmp/contract.pdf"), isFilePromise: true),
            DroppedObject(imageData: Data([1, 2, 3]))
        ],
        recognized: [
            RecognizedObject(type: .file, displayName: "contract.pdf", suggestedTitle: "Review contract"),
            RecognizedObject(type: .image, displayName: "screenshot.png")
        ]
    )

    f.vm.removeObject(at: 0)

    #expect(f.vm.draft.objects.count == 1)
    #expect(f.vm.draft.objects.first?.displayName == "screenshot.png")

    await f.vm.save()

    let attachments = await f.attachmentRepository.all
    #expect(attachments.count == 1)
    #expect(attachments.first?.kind == .image)
    // The image's data was written into the container.
    #expect(attachments.first?.localCopyPath != nil)
}

// MARK: - Natural-language dates

@Test @MainActor
func typingNaturalLanguageDateInTitle_updatesDates() {
    let f = Fixture()
    f.vm.prepare(dropped: [], recognized: [])

    f.vm.draft.title = "Ship it in two days"

    // Tuesday + 2 days = Thursday; a date-only match resolves to the business
    // start, with the due time at that day's EOB.
    #expect(f.vm.draft.startAt == date(2026, 11, 5, hour: 9))
    #expect(f.vm.draft.endAt == date(2026, 11, 5, hour: 17))
}

@Test @MainActor
func typingNaturalLanguageDateInDescription_updatesDates() {
    let f = Fixture()
    f.vm.prepare(
        dropped: [],
        recognized: [
            RecognizedObject(type: .file, displayName: "contract.pdf", suggestedTitle: "Review contract")
        ]
    )

    f.vm.draft.descriptionMd = "due midnight"

    // Midnight of "now" (Tue 10:00) is already past, so it rolls to the next
    // day; the due time is that day's EOB.
    #expect(f.vm.draft.startAt == date(2026, 11, 4, hour: 0))
    #expect(f.vm.draft.endAt == date(2026, 11, 4, hour: 17))
}

@Test @MainActor
func manualDates_surviveTypingDatelessTitles() {
    let f = Fixture()
    f.vm.prepare(
        dropped: [],
        recognized: [
            RecognizedObject(type: .file, displayName: "contract.pdf", suggestedTitle: "Review contract")
        ]
    )

    f.vm.draft.startAt = date(2026, 11, 3, hour: 13, minute: 30)
    f.vm.draft.endAt = date(2026, 11, 3, hour: 15)
    f.vm.draft.title = "Call Sam"

    #expect(f.vm.draft.startAt == date(2026, 11, 3, hour: 13, minute: 30))
    #expect(f.vm.draft.endAt == date(2026, 11, 3, hour: 15))
}

@Test @MainActor
func manualDates_areHonoredOnSave() async {
    let f = Fixture()
    f.vm.prepare(dropped: [], recognized: [])
    f.vm.draft.title = "Standup"
    f.vm.draft.startAt = date(2026, 11, 3, hour: 8, minute: 15)
    f.vm.draft.endAt = date(2026, 11, 3, hour: 8, minute: 45)

    await f.vm.save()

    #expect(f.vm.savedItem?.startAt == date(2026, 11, 3, hour: 8, minute: 15))
    #expect(f.vm.savedItem?.endAt == date(2026, 11, 3, hour: 8, minute: 45))
}

// MARK: - cancel / parents

@Test @MainActor
func cancel_resetsDraftAndCallsOnCancel() {
    let cancels = CancelLog()
    let f = Fixture(onCancel: { cancels.record() })
    f.vm.prepare(
        dropped: [DroppedObject(fileURL: URL(fileURLWithPath: "/tmp/contract.pdf"))],
        recognized: [
            RecognizedObject(type: .file, displayName: "contract.pdf", suggestedTitle: "Review contract")
        ]
    )
    f.vm.draft.title = "Edited"

    f.vm.cancel()

    #expect(f.vm.draft.title.isEmpty)
    #expect(f.vm.draft.objects.isEmpty)
    #expect(f.vm.savedItem == nil)
    #expect(f.vm.lastError == nil)
    #expect(cancels.count == 1)
}

@Test @MainActor
func setParents_exposesOptionsToSheet() {
    let f = Fixture()
    let options = [
        CaptureParentOption(id: UUIDv7.new(), title: "Website"),
        CaptureParentOption(id: UUIDv7.new(), title: "Marketing")
    ]

    f.vm.setParents(options)

    #expect(f.vm.parents == options)
}

// MARK: - Async enrichment (driver.md §7 step 5)

@Test @MainActor
func applyEnrichment_updatesUrlTitleWhileStillInferred() {
    let f = Fixture()
    let source = URL(string: "https://example.com/article")!
    f.vm.prepare(
        dropped: [DroppedObject(url: source)],
        recognized: [
            RecognizedObject(
                type: .url,
                displayName: "example.com",
                reference: source.absoluteString,
                suggestedTitle: "example.com"
            )
        ]
    )
    #expect(f.vm.draft.title == "example.com")

    var enriched = f.vm.draft
    enriched.objects[0].displayName = "Example Domain"
    enriched.objects[0].suggestedTitle = "Example Domain"
    f.vm.applyEnrichment(enriched)

    #expect(f.vm.draft.objects[0].displayName == "Example Domain")
    #expect(f.vm.draft.title == "Example Domain")
}

@Test @MainActor
func applyEnrichment_preservesUserEditedTitle() {
    let f = Fixture()
    let source = URL(string: "https://example.com/article")!
    f.vm.prepare(
        dropped: [DroppedObject(url: source)],
        recognized: [
            RecognizedObject(
                type: .url,
                displayName: "example.com",
                reference: source.absoluteString,
                suggestedTitle: "example.com"
            )
        ]
    )
    f.vm.draft.title = "Read the article"

    var enriched = f.vm.draft
    enriched.objects[0].displayName = "Example Domain"
    enriched.objects[0].suggestedTitle = "Example Domain"
    f.vm.applyEnrichment(enriched)

    #expect(f.vm.draft.objects[0].displayName == "Example Domain")
    #expect(f.vm.draft.title == "Read the article")
}

@Test @MainActor
func applyEnrichment_ignoresMismatchedDrafts() {
    let f = Fixture()
    f.vm.prepare(dropped: [], recognized: [])
    f.vm.draft.title = "Keep me"

    var enriched = f.vm.draft
    enriched.objects = [RecognizedObject(type: .text, displayName: "Unexpected")]
    f.vm.applyEnrichment(enriched)

    #expect(f.vm.draft.objects.isEmpty)
    #expect(f.vm.draft.title == "Keep me")
}

// MARK: - AI suggestions (driver.md §8)

@Test @MainActor
func applySuggestion_fillsUntouchedFields() {
    let f = Fixture()
    f.vm.prepare(
        dropped: [],
        recognized: [
            RecognizedObject(
                type: .file,
                displayName: "notes.txt",
                suggestedTitle: "notes"
            )
        ]
    )

    f.vm.applySuggestion(
        TaskSuggestion(
            title: "Review notes",
            summary: "Skim the notes before standup.",
            priority: .urgent,
            actions: ["Open the file", "Reply to Sam"]
        )
    )

    #expect(f.vm.draft.title == "Review notes")
    #expect(f.vm.draft.descriptionMd.contains("Skim the notes"))
    #expect(f.vm.draft.descriptionMd.contains("- [ ] Open the file"))
    #expect(f.vm.draft.priority == .urgent)
}

@Test @MainActor
func applySuggestion_preservesUserEdits() {
    let f = Fixture()
    f.vm.prepare(
        dropped: [],
        recognized: [
            RecognizedObject(
                type: .file,
                displayName: "notes.txt",
                suggestedTitle: "notes"
            )
        ]
    )
    f.vm.draft.title = "My title"
    f.vm.draft.descriptionMd = "My notes"
    f.vm.draft.priority = .low

    f.vm.applySuggestion(
        TaskSuggestion(title: "AI title", summary: "AI summary", priority: .urgent)
    )

    #expect(f.vm.draft.title == "My title")
    #expect(f.vm.draft.descriptionMd == "My notes")
    #expect(f.vm.draft.priority == .low)
}

@Test @MainActor
func applySuggestion_doesNotReparseDatesFromSummary() {
    let f = Fixture()
    f.vm.prepare(dropped: [], recognized: [])
    let start = f.vm.draft.startAt
    let end = f.vm.draft.endAt

    f.vm.applySuggestion(
        TaskSuggestion(
            title: "Plan the launch",
            summary: "This is due tomorrow at 3pm."
        )
    )

    #expect(f.vm.draft.startAt == start)
    #expect(f.vm.draft.endAt == end)
}

// MARK: - ⌥-drop splitting (FR-01)

@Test @MainActor
func splitDrop_createsOneTaskPerObjectWithItsOwnAttachment() async {
    let f = Fixture()
    let first = RecognizedObject(
        type: .file,
        displayName: "report.pdf",
        suggestedTitle: "report"
    )
    let second = RecognizedObject(
        type: .file,
        displayName: "notes.txt",
        suggestedTitle: "notes"
    )
    f.vm.prepare(
        dropped: [
            DroppedObject(fileURL: URL(fileURLWithPath: "/tmp/report.pdf")),
            DroppedObject(fileURL: URL(fileURLWithPath: "/tmp/notes.txt")),
        ],
        recognized: [first, second],
        splitIntoTasks: true
    )
    #expect(f.vm.splitsIntoTasks)

    await f.vm.save()

    #expect(f.vm.lastError == nil)
    let items = await f.repository.allItems()
    #expect(items.count == 2)
    #expect(Set(items.map(\.title)) == Set(["report", "notes"]))

    let attachments = await f.attachmentRepository.all
    #expect(attachments.count == 2)
    #expect(Set(attachments.map(\.itemId)) == Set(items.map(\.id)))
    #expect(Set(attachments.map(\.displayName)) == Set(["report.pdf", "notes.txt"]))
}

@Test @MainActor
func singleObjectDrop_ignoresSplitFlag() async {
    let f = Fixture()
    f.vm.prepare(
        dropped: [DroppedObject(fileURL: URL(fileURLWithPath: "/tmp/report.pdf"))],
        recognized: [
            RecognizedObject(type: .file, displayName: "report.pdf", suggestedTitle: "report")
        ],
        splitIntoTasks: true
    )
    #expect(!f.vm.splitsIntoTasks)

    await f.vm.save()

    #expect(await f.repository.allItems().count == 1)
}

// MARK: - Retry after a partial save

private actor FlakyAttachmentRepository: AttachmentRepository {
    struct Failure: Error {}
    private var shouldFail = true
    private(set) var stored: [TodayFlowCore.Attachment] = []

    func attachments(for itemId: UUIDv7) async -> [TodayFlowCore.Attachment] {
        stored.filter { $0.itemId == itemId }
    }

    func save(_ attachment: TodayFlowCore.Attachment) async throws {
        if shouldFail {
            shouldFail = false
            throw Failure()
        }
        stored.append(attachment)
    }

    func delete(_ id: UUIDv7) async throws {
        stored.removeAll { $0.id == id }
    }

    var count: Int { stored.count }
}

@Test @MainActor
func retryingASaveAfterAnAttachmentFailure_doesNotDuplicateTheTask() async {
    let repository = InMemoryWorkItemRepository()
    let attachments = FlakyAttachmentRepository()
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let model = CaptureViewModel(
        repository: repository,
        attachmentRepository: attachments,
        materializer: Materializer(
            fileAccess: FakeFileAccess(),
            attachmentsDirectory: URL(fileURLWithPath: "/tmp/todayflow-retry")
        ),
        clock: { now }
    )
    model.prepare(
        dropped: [DroppedObject(fileURL: URL(fileURLWithPath: "/tmp/photo.png"))],
        recognized: [RecognizedObject(type: .image, displayName: "photo.png")]
    )
    model.draft.title = "Photo"

    await model.save()
    #expect(model.lastError != nil)
    #expect(await repository.allItems().count == 1)
    #expect(await attachments.count == 0)

    await model.save()
    #expect(model.lastError == nil)
    #expect(await repository.allItems().count == 1)
    #expect(await attachments.count == 1)
}

// MARK: - Email summary

private struct FixedEmailSummarizer: EmailSummarizer {
    let result: String
    func summarize(_ email: EmailDigest) async throws -> String { result }
}

@Test @MainActor
func savingAnEmailDropStoresTheGeneratedSummary() async {
    let f = Fixture()
    f.vm.emailSummarizer = FixedEmailSummarizer(
        result: "Carol asks for the Q3 budget by Friday and needs the vendor totals."
    )
    let recognized = RecognizedObject(
        type: .email,
        uti: "org.rfc822-message",
        displayName: "Q3 budget",
        sourceApp: "com.apple.mail",
        metadata: [MetadataKeys.from: "Carol <carol@example.com>"],
        suggestedTitle: "Q3 budget review",
        previewText: "Please review the Q3 budget and send the vendor totals by Friday."
    )
    let dropped = DroppedObject(
        url: URL(string: "message://%3C123@example.com%3E")!,
        sourceApp: "com.apple.mail",
        uti: .url
    )
    f.vm.prepare(dropped: [dropped], recognized: [recognized])
    f.vm.draft.title = "Q3 budget review"

    await f.vm.save()
    let id = try! #require(f.vm.savedItem?.id)

    var summary = ""
    for _ in 0..<50 {
        if let item = await f.repository.item(id), !item.summary.isEmpty {
            summary = item.summary
            break
        }
        try? await Task.sleep(for: .milliseconds(20))
    }
    #expect(summary.contains("Carol"))
}

@Test @MainActor
func savingAnEmailWithoutASummarizerLeavesTheSummaryEmpty() async {
    let f = Fixture()
    let recognized = RecognizedObject(
        type: .email,
        displayName: "No AI",
        suggestedTitle: "No AI summary",
        previewText: "Body"
    )
    f.vm.prepare(
        dropped: [DroppedObject(url: URL(string: "message://x")!)],
        recognized: [recognized]
    )
    f.vm.draft.title = "No AI summary"

    await f.vm.save()
    let id = try! #require(f.vm.savedItem?.id)
    #expect(await f.repository.item(id)?.summary == "")
}

@Test @MainActor
func savingAnEmailResolvesTheSummarizerAtSaveTime() async {
    let f = Fixture()
    f.vm.emailSummarizerProvider = {
        FixedEmailSummarizer(result: "Resolved at save time.")
    }
    let recognized = RecognizedObject(
        type: .email,
        displayName: "Late provider",
        suggestedTitle: "Late provider",
        previewText: "Body text"
    )
    f.vm.prepare(
        dropped: [DroppedObject(url: URL(string: "message://late")!)],
        recognized: [recognized]
    )
    f.vm.draft.title = "Late provider"

    await f.vm.save()
    let id = try! #require(f.vm.savedItem?.id)

    var summary = ""
    for _ in 0..<50 {
        if let item = await f.repository.item(id), !item.summary.isEmpty {
            summary = item.summary
            break
        }
        try? await Task.sleep(for: .milliseconds(20))
    }
    #expect(summary == "Resolved at save time.")
}

// MARK: - Contact drops

private let vcardText = """
BEGIN:VCARD
VERSION:3.0
N:Smith;Jane;;;
EMAIL:jane@acme.com
TEL:+1 555 0100
ORG:Acme
END:VCARD
"""

private func contactObject(
    firstName: String = "Jane",
    lastName: String = "Smith",
    email: String = "jane@acme.com",
    company: String = "Acme"
) -> RecognizedObject {
    RecognizedObject(
        type: .contact,
        displayName: "\(firstName) \(lastName)",
        suggestedTitle: "Follow up with \(firstName) \(lastName)",
        previewText: email,
        contact: ImportedContact(
            firstName: firstName,
            lastName: lastName,
            company: company,
            emails: [email],
            source: "contacts"
        )
    )
}

@Test @MainActor
func contactDropAddsToContactsAndLinksTheTask() async {
    let f = Fixture()
    f.vm.prepare(
        dropped: [DroppedObject(text: vcardText, sourceApp: "contacts")],
        recognized: [contactObject()]
    )
    await f.vm.loadContactGroups()
    #expect(f.vm.contactDrops.count == 1)
    #expect(f.vm.contactDrops[0].duplicate == nil)

    await f.vm.save()
    let taskId = try! #require(f.vm.savedItem?.id)
    let contacts = await f.contactRepository.contacts()
    #expect(contacts.count == 1)
    #expect(contacts.first?.firstName == "Jane")
    #expect(await f.contactRepository.contacts(forTask: taskId).map(\.id) == contacts.map(\.id))
}

@Test @MainActor
func contactDropCanBeExcludedFromContacts() async {
    let f = Fixture()
    f.vm.prepare(
        dropped: [DroppedObject(text: vcardText, sourceApp: "contacts")],
        recognized: [contactObject()]
    )
    await f.vm.loadContactGroups()
    f.vm.contactDrops[0].addToContacts = false

    await f.vm.save()
    #expect(await f.contactRepository.contacts().isEmpty)
}

@Test @MainActor
func contactDropWithoutAMatch_isAddedAsANewContact() async {
    let f = Fixture()
    try? await f.contactRepository.save(Contact(firstName: "Bob", emails: ["bob@else.com"]))
    f.vm.prepare(
        dropped: [DroppedObject(text: vcardText, sourceApp: "contacts")],
        recognized: [contactObject()]
    )
    await f.vm.loadContactGroups()
    #expect(f.vm.contactDrops[0].match == nil)

    await f.vm.save()
    #expect(await f.contactRepository.contacts().count == 2)
}

@Test @MainActor
func contactDropWithAMatch_asksBeforeSaving() async {
    let f = Fixture()
    let existing = Contact(firstName: "Jane", company: "", emails: ["jane@acme.com"])
    try? await f.contactRepository.save(existing)
    f.vm.prepare(
        dropped: [DroppedObject(text: vcardText, sourceApp: "contacts")],
        recognized: [contactObject()]
    )
    await f.vm.loadContactGroups()
    #expect(f.vm.contactDrops[0].duplicate?.id == existing.id)
    #expect(f.vm.contactDrops[0].choice == nil)

    await f.vm.save()
    // Nothing saved yet: the compare window is open.
    #expect(f.vm.savedItem == nil)
    #expect(f.vm.comparingContactDrop?.id == f.vm.contactDrops[0].id)

    let draft = ContactMergeDraft(
        existing: existing,
        dropped: f.vm.contactDrops[0].imported.contact(deviceId: "t", at: .now)
    )
    await f.vm.chooseContactDrop(.merge(draft))
    // Choosing continues the save.
    let taskId = try! #require(f.vm.savedItem?.id)
    let contacts = await f.contactRepository.contacts()
    #expect(contacts.count == 1)
    #expect(contacts.first?.company == "Acme")
    #expect(await f.contactRepository.contacts(forTask: taskId).count == 1)
}

@Test @MainActor
func contactDropCanKeepBoth() async {
    let f = Fixture()
    try? await f.contactRepository.save(
        Contact(firstName: "Jane", emails: ["jane@acme.com"])
    )
    f.vm.prepare(
        dropped: [DroppedObject(text: vcardText, sourceApp: "contacts")],
        recognized: [contactObject()]
    )
    await f.vm.loadContactGroups()
    f.vm.contactDrops[0].choice = .keepBoth

    await f.vm.save()
    #expect(await f.contactRepository.contacts().count == 2)
}

@Test @MainActor
func contactDropCanReplaceTheExistingContact() async {
    let f = Fixture()
    let existing = Contact(firstName: "Janet", company: "Old Co", emails: ["jane@acme.com"])
    try? await f.contactRepository.save(existing)
    f.vm.prepare(
        dropped: [DroppedObject(text: vcardText, sourceApp: "contacts")],
        recognized: [contactObject()]
    )
    await f.vm.loadContactGroups()
    f.vm.contactDrops[0].choice = .replace

    await f.vm.save()
    let contacts = await f.contactRepository.contacts()
    #expect(contacts.count == 1)
    #expect(contacts.first?.id == existing.id)
    #expect(contacts.first?.firstName == "Jane")
    #expect(contacts.first?.company == "Acme")
}

@Test @MainActor
func cancellingTheCompare_savesNothing() async {
    let f = Fixture()
    try? await f.contactRepository.save(Contact(firstName: "Jane", emails: ["jane@acme.com"]))
    f.vm.prepare(
        dropped: [DroppedObject(text: vcardText, sourceApp: "contacts")],
        recognized: [contactObject()]
    )
    await f.vm.loadContactGroups()
    await f.vm.save()
    f.vm.cancelContactCompare()
    #expect(f.vm.savedItem == nil)
    #expect(f.vm.comparingContactDrop == nil)
}

@Test @MainActor
func contactDropCanBeMappedToAGroup() async {
    let f = Fixture()
    let group = ContactGroup(name: "Customers")
    try? await f.contactRepository.saveGroup(group)
    f.vm.prepare(
        dropped: [DroppedObject(text: vcardText, sourceApp: "contacts")],
        recognized: [contactObject()]
    )
    await f.vm.loadContactGroups()
    #expect(f.vm.contactGroups.map(\.name) == ["Customers"])
    f.vm.contactDrops[0].groupId = group.id

    await f.vm.save()
    let contact = try! #require(await f.contactRepository.contacts().first)
    #expect(await f.contactRepository.groupIds(for: contact.id) == [group.id])
}


@Test @MainActor
func save_persistsRecurrence() async {
    let f = Fixture()
    f.vm.prepare(dropped: [], recognized: [])
    f.vm.draft.title = "Daily standup"
    f.vm.draft.recurrence = .daily

    await f.vm.save()

    #expect(f.vm.lastError == nil)
    #expect(f.vm.savedItem?.recurrence == .daily)
}

// MARK: - Start time, sheet drops, new project

@Test @MainActor
func emptyCapture_startsNow_andAfterHoursIsDueAtEndOfDay() async {
    let evening = date(2026, 11, 3, hour: 19)
    let model = CaptureViewModel(
        repository: InMemoryWorkItemRepository(),
        attachmentRepository: InMemoryAttachmentRepository(),
        materializer: Materializer(
            fileAccess: FakeFileAccess(),
            attachmentsDirectory: URL(fileURLWithPath: "/tmp/todayflow-start-now")
        ),
        calendar: WorkCalendar(calendar: testCalendar),
        clock: { evening }
    )
    model.prepare(dropped: [], recognized: [])
    #expect(model.draft.startAt == evening)
    #expect(model.draft.endAt > evening)
    #expect(testCalendar.isDate(model.draft.endAt, inSameDayAs: evening))
}

@Test @MainActor
func droppingOntoTheOpenSheet_addsObjectsAndKeepsTheTypedTitle() async {
    let f = Fixture()
    f.vm.prepare(dropped: [], recognized: [])
    f.vm.draft.title = "My own title"

    f.vm.addObjects(
        dropped: [DroppedObject(text: "first note")],
        recognized: [RecognizedObject(type: .text, displayName: "first note", suggestedTitle: "first note")]
    )
    f.vm.addObjects(
        dropped: [DroppedObject(text: "second note")],
        recognized: [RecognizedObject(type: .text, displayName: "second note")]
    )

    #expect(f.vm.draft.objects.map(\.displayName) == ["first note", "second note"])
    #expect(f.vm.draft.title == "My own title")
}

@Test @MainActor
func droppingOntoAnEmptySheet_fillsTheTitle() async {
    let f = Fixture()
    f.vm.prepare(dropped: [], recognized: [])
    f.vm.addObjects(
        dropped: [DroppedObject(text: "Quarterly report")],
        recognized: [RecognizedObject(type: .text, displayName: "Quarterly report", suggestedTitle: "Quarterly report")]
    )
    #expect(f.vm.draft.title.isEmpty == false)
}

@Test @MainActor
func createProjectFromTheSheet_selectsIt_andReusesAnExistingName() async {
    let f = Fixture()
    f.vm.prepare(dropped: [], recognized: [])
    await f.vm.createProject(named: "  Website  ")

    let projects = await f.repository.allItems().filter { $0.kind == .project }
    #expect(projects.map(\.title) == ["Website"])
    #expect(f.vm.draft.parentId == projects.first?.id)
    #expect(f.vm.parents.map(\.title) == ["Website"])

    await f.vm.createProject(named: "website")
    #expect(await f.repository.allItems().filter { $0.kind == .project }.count == 1)
}

@MainActor
@Test("A new task starts at the top of the current hour and is due after it")
func newTask_startsAtTheCurrentHour_andIsDueLater() async {
    let afternoon = date(2026, 11, 3, hour: 13, minute: 34)
    let model = CaptureViewModel(
        repository: InMemoryWorkItemRepository(),
        attachmentRepository: InMemoryAttachmentRepository(),
        materializer: Materializer(
            fileAccess: FakeFileAccess(),
            attachmentsDirectory: URL(fileURLWithPath: "/tmp/todayflow-start-hour")
        ),
        calendar: WorkCalendar(calendar: testCalendar),
        clock: { afternoon }
    )
    #expect(model.draft.startAt == date(2026, 11, 3, hour: 13))
    #expect(model.draft.endAt == date(2026, 11, 3, hour: 17))

    // After hours the due time is 23:59 the same day, still after the start.
    let night = date(2026, 11, 3, hour: 23, minute: 59, second: 30)
    let late = CaptureViewModel(
        repository: InMemoryWorkItemRepository(),
        attachmentRepository: InMemoryAttachmentRepository(),
        materializer: Materializer(
            fileAccess: FakeFileAccess(),
            attachmentsDirectory: URL(fileURLWithPath: "/tmp/todayflow-start-hour")
        ),
        calendar: WorkCalendar(calendar: testCalendar),
        clock: { night }
    )
    #expect(late.draft.startAt == date(2026, 11, 3, hour: 23))
    #expect(late.draft.endAt > late.draft.startAt)
}

// MARK: - Long names

@Test @MainActor
func save_aDropWithAVeryLongName_stillBecomesATask() async {
    let f = Fixture()
    let name = Array(repeating: "meeting notes and actions", count: 12).joined(separator: " ")
    #expect(name.count > 200)
    f.vm.prepare(
        dropped: [DroppedObject(text: name)],
        recognized: [RecognizedObject(type: .text, displayName: "Pasted text", suggestedTitle: name, previewText: name)]
    )

    await f.vm.save()

    #expect(f.vm.lastError == nil)
    #expect(f.vm.savedItem != nil)
    #expect((f.vm.savedItem?.title.count ?? 999) <= 200)
    // Nothing is lost: the whole text is in the notes.
    #expect(f.vm.savedItem?.descriptionMd == name)
}

@Test @MainActor
func save_aTypedTitleOver200_saysSoInWords() async {
    let f = Fixture()
    f.vm.draft.title = String(repeating: "a", count: 230)

    await f.vm.save()

    #expect(f.vm.savedItem == nil)
    #expect(f.vm.lastError?.contains("200") == true)
    #expect(f.vm.lastError?.contains("error 2") != true)
}
