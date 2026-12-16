import Foundation
import Testing
import TodayFlowCore
import TodayFlowFeatures

@Suite("Contacts window drops")
@MainActor
struct ContactsDropTests {
    private func make() -> (ContactsViewModel, InMemoryContactRepository, InMemoryWorkItemRepository) {
        let contacts = InMemoryContactRepository()
        let workItems = InMemoryWorkItemRepository()
        let model = ContactsViewModel(
            repository: contacts,
            workItems: workItems,
            clock: { Date(timeIntervalSince1970: 1_800_000_000) }
        )
        return (model, contacts, workItems)
    }

    @Test func droppedContacts_withoutAMatch_areAddedAsNew() async {
        let (model, contacts, _) = make()
        try? await contacts.save(Contact(firstName: "Jane", emails: ["jane@acme.com"]))
        await model.importDropped([ImportedContact(firstName: "Bob", emails: ["bob@acme.com"], source: "vcard")], into: nil)
        #expect(await contacts.contacts().count == 2)
        #expect(model.pendingDrops.isEmpty)
    }

    @Test func droppedContacts_withAMatch_waitForAChoice() async {
        let (model, contacts, _) = make()
        let jane = Contact(firstName: "Jane", emails: ["jane@acme.com"])
        try? await contacts.save(jane)
        await model.importDropped([
            ImportedContact(firstName: "Jane", company: "Acme", emails: ["jane@acme.com"], source: "vcard"),
            ImportedContact(firstName: "Jane", emails: ["jane@acme.com"], phones: ["+1 555 0100"], source: "vcard"),
            ImportedContact(firstName: "Bob", emails: ["bob@acme.com"], source: "vcard"),
        ], into: nil)
        // Bob is added; the two Janes wait. Nothing is merged on its own.
        #expect(await contacts.contacts().count == 2)
        #expect(model.pendingDrops.count == 2)
        #expect(model.pendingDropProgress == "1 of 2")
        #expect(await contacts.contact(jane.id)?.company == "")

        await model.resolvePendingDrop(.replace)
        #expect(await contacts.contact(jane.id)?.company == "Acme")
        #expect(model.pendingDropProgress == "2 of 2")

        await model.resolvePendingDrop(.keepBoth)
        #expect(await contacts.contacts().count == 3)
        #expect(model.pendingDrops.isEmpty)
        #expect(model.lastMessage == "Added 2 · replaced 1 contacts.")
    }

    @Test func droppedContacts_canBeSkipped() async {
        let (model, contacts, _) = make()
        try? await contacts.save(Contact(firstName: "Jane", emails: ["jane@acme.com"]))
        await model.importDropped([ImportedContact(firstName: "Jane", emails: ["jane@acme.com"], source: "vcard")], into: nil)
        model.skipPendingDrop()
        #expect(await contacts.contacts().count == 1)
        #expect(model.pendingDrops.isEmpty)
    }

    // MARK: - A contact dragged inside the window

    private func seeded() async -> (ContactsViewModel, InMemoryContactRepository, [Contact], [ContactGroup]) {
        let (model, repository, _) = make()
        let people = ["Ana", "Ben", "Carla"].map { Contact(firstName: $0, emails: ["\($0.lowercased())@example.com"]) }
        for person in people { try? await repository.save(person) }
        await model.load()
        await model.addGroup(name: "Customers")
        await model.addGroup(name: "Vendors")
        return (model, repository, people, model.groups)
    }

    @Test func aDropFromTheList_showsAtOnce_beforeTheSaveFinishes() async {
        let (model, repository, people, groups) = await seeded()
        let provider = ContactDragPayload(contactId: people[0].id, sourceGroupId: nil).itemProvider()

        // No `await` between the drop and these checks: the window is
        // already right when the drop handler returns.
        #expect(model.handleDrop([provider], into: groups[0].id))
        #expect(model.contactCount(in: groups[0]) == 1)
        #expect(model.groups(for: people[0]).map(\.name) == ["Customers"])
        #expect(model.lastMessage == "Added Ana to Customers.")

        await model.waitForSaves()
        #expect(await repository.groupIds(for: people[0].id) == [groups[0].id])
        #expect(model.lastError == nil)
    }

    @Test func theDraggedContact_isUsedOnce() {
        let payload = ContactDragPayload(contactId: UUIDv7.new(), sourceGroupId: nil)
        let provider = payload.itemProvider()
        // A card from another app does not pick up the last in-app drag.
        let card = NSItemProvider(item: "BEGIN:VCARD" as NSString, typeIdentifier: "public.vcard")
        #expect(ContactDragSession.take(for: [card]) == nil)
        #expect(ContactDragSession.take(for: [provider]) == payload)
        #expect(ContactDragSession.take(for: [provider]) == nil)
    }

    @Test func twoQuickDrops_areBothSaved_inOrder() async {
        let (model, repository, people, groups) = await seeded()
        let first = ContactDragPayload(contactId: people[0].id, sourceGroupId: nil).itemProvider()
        #expect(model.handleDrop([first], into: groups[0].id))
        let second = ContactDragPayload(contactId: people[0].id, sourceGroupId: nil).itemProvider()
        #expect(model.handleDrop([second], into: groups[1].id))
        #expect(model.groups(for: people[0]).count == 2)

        await model.waitForSaves()
        #expect(Set(await repository.groupIds(for: people[0].id)) == Set(groups.map(\.id)))
    }

    @Test func droppingTheSameContactAgain_saysItIsAlreadyThere() async {
        let (model, repository, people, groups) = await seeded()
        await model.moveContact(ContactDragPayload(contactId: people[1].id, sourceGroupId: nil), into: groups[0].id)
        let again = ContactDragPayload(contactId: people[1].id, sourceGroupId: nil).itemProvider()
        #expect(model.handleDrop([again], into: groups[0].id))
        #expect(model.lastMessage == "Ben is already in Customers.")
        await model.waitForSaves()
        #expect(await repository.groupIds(for: people[1].id) == [groups[0].id])
        #expect(model.contactCount(in: groups[0]) == 1)
    }

    @Test func aContactMovedOutOfTheGroupOnScreen_leavesTheListAtOnce() async {
        let (model, repository, people, groups) = await seeded()
        await model.moveContact(ContactDragPayload(contactId: people[0].id, sourceGroupId: nil), into: groups[0].id)
        await model.moveContact(ContactDragPayload(contactId: people[1].id, sourceGroupId: nil), into: groups[0].id)
        model.sidebarSelection = .group(groups[0].id)
        model.selectedContactID = people[0].id
        #expect(model.filteredContacts.map(\.firstName) == ["Ana", "Ben"])

        let provider = ContactDragPayload(contactId: people[0].id, sourceGroupId: groups[0].id).itemProvider()
        #expect(model.handleDrop([provider], into: groups[1].id))
        #expect(model.filteredContacts.map(\.firstName) == ["Ben"])
        #expect(model.selectedContactID == people[1].id)
        #expect(model.contactCount(in: groups[0]) == 1)
        #expect(model.contactCount(in: groups[1]) == 1)
        #expect(model.lastMessage == "Moved Ana to Vendors.")

        await model.waitForSaves()
        #expect(await repository.groupIds(for: people[0].id) == [groups[1].id])
    }

    @Test func theList_followsSearchAndGroup_withoutAReload() async {
        let (model, _, people, groups) = await seeded()
        await model.moveContact(ContactDragPayload(contactId: people[2].id, sourceGroupId: nil), into: groups[1].id)
        #expect(model.filteredContacts.count == 3)
        model.searchText = "  BEN "
        #expect(model.filteredContacts.map(\.firstName) == ["Ben"])
        model.searchText = ""
        model.selectedGroupID = groups[1].id
        #expect(model.filteredContacts.map(\.firstName) == ["Carla"])
        model.searchText = "ana"
        #expect(model.filteredContacts.isEmpty)
        #expect(model.emptyListReason == .noSearchResults("ana"))
        model.searchText = ""
        model.selectedGroupID = nil
        #expect(model.filteredContacts.count == 3)
    }
}
