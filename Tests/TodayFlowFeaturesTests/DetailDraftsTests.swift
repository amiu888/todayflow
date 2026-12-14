import Foundation
import Testing
import TodayFlowCore
import TodayFlowFeatures

// Text typed into the task window but not added yet (a note, a checklist
// step, a subtask, a note being edited) must never be lost on close.

@MainActor
private struct DraftFixture {
    let repository = InMemoryWorkItemRepository()
    let actions = InMemoryActionItemRepository()
    let item: WorkItem
    let model: DetailViewModel

    init(_ item: WorkItem = WorkItem(title: "Call the supplier")) async {
        self.item = item
        await repository.seed(item)
        model = DetailViewModel(
            itemId: item.id,
            repository: repository,
            linkRepository: InMemoryLinkRepository(),
            attachmentRepository: InMemoryAttachmentRepository(),
            actionRepository: actions
        )
        await model.load()
    }
}

@Test @MainActor
func aTypedNoteThatWasNotAdded_countsAsUnsaved() async {
    let f = await DraftFixture()
    #expect(!f.model.hasPendingDrafts)
    #expect(f.model.pendingDraftSummary.isEmpty)

    f.model.drafts.note = "They will call back on Friday"

    #expect(f.model.hasPendingDrafts)
    #expect(f.model.pendingDraftSummary == ["A note you typed but didn't add"])
    // Typing alone stores nothing.
    #expect(await f.repository.item(f.item.id)?.descriptionMd == "")
}

@Test @MainActor
func onlySpaces_areNotADraft() async {
    let f = await DraftFixture()
    f.model.drafts.note = "  \n "
    f.model.drafts.checklistItem = " "
    f.model.drafts.subtaskTitle = "\t"
    #expect(!f.model.hasPendingDrafts)
}

@Test @MainActor
func savingEverything_addsTheTypedNote_andTheOtherEdits() async {
    let f = await DraftFixture()
    f.model.edit.title = "Call the supplier today"
    f.model.drafts.note = "They will call back on Friday"

    let saved = await f.model.commitIncludingDrafts()

    #expect(saved)
    #expect(f.model.drafts.note.isEmpty)
    #expect(!f.model.hasPendingDrafts)
    #expect(!f.model.hasUnsavedChanges)
    let stored = await f.repository.item(f.item.id)
    #expect(stored?.title == "Call the supplier today")
    #expect(f.model.notes.map(\.text) == ["They will call back on Friday"])
    #expect(stored?.descriptionMd.contains("They will call back on Friday") == true)
}

@Test @MainActor
func theSaveButton_keepsANoteTheUserForgotToAdd() async {
    let f = await DraftFixture()
    var closed: [String] = []
    f.model.onSavedAndClosed = { closed.append($0) }
    f.model.drafts.note = "Price agreed: 420"

    await f.model.saveAndClose()

    #expect(closed == ["Saved"])
    #expect(await f.repository.item(f.item.id)?.descriptionMd.contains("Price agreed: 420") == true)
}

@Test @MainActor
func savingEverything_addsTheTypedChecklistStepAndSubtask() async {
    let f = await DraftFixture()
    f.model.drafts.checklistItem = "Email the quote"
    f.model.drafts.subtaskTitle = "Check the contract"
    #expect(f.model.pendingDraftSummary == [
        "A checklist step you typed but didn't add",
        "A subtask you typed but didn't add",
    ])

    let saved = await f.model.commitIncludingDrafts()

    #expect(saved)
    #expect(f.model.drafts == DetailDrafts())
    #expect(await f.actions.actions(for: f.item.id).map(\.text) == ["Email the quote"])
    #expect(await f.repository.children(of: f.item.id).map(\.title) == ["Check the contract"])
}

@Test @MainActor
func aNoteBeingEdited_isSavedToo_andKeepsItsPlace() async {
    let f = await DraftFixture()
    await f.model.addNote("First version")
    let note = try! #require(f.model.notes.first)

    f.model.drafts.editingNoteId = note.id
    f.model.drafts.editingNoteText = note.text
    #expect(!f.model.hasPendingDrafts) // opened for editing, nothing changed

    f.model.drafts.editingNoteText = "Second version"
    #expect(f.model.pendingDraftSummary == ["A change to a note you didn't save"])

    #expect(await f.model.commitIncludingDrafts())
    #expect(f.model.notes.map(\.text) == ["Second version"])
    #expect(f.model.drafts.editingNoteId == nil)
    #expect(await f.repository.item(f.item.id)?.descriptionMd.contains("Second version") == true)
}

@Test @MainActor
func discardingDrafts_storesNothing() async {
    let f = await DraftFixture()
    f.model.drafts.note = "Never mind"
    f.model.drafts.checklistItem = "Nothing"

    f.model.discardDrafts()

    #expect(!f.model.hasPendingDrafts)
    #expect(await f.repository.item(f.item.id)?.descriptionMd == "")
    #expect(await f.actions.actions(for: f.item.id).isEmpty)
}
