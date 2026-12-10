import Foundation
import Testing
import TodayFlowCore
import TodayFlowPersistence

@Suite("GRDBContactRepository")
struct GRDBContactRepositoryTests {
    @Test func contactRoundTripsEveryField() async throws {
        let db = try TestDB.inMemory()
        let contact = Contact(
            firstName: "Jane",
            lastName: "Smith",
            company: "Acme",
            jobTitle: "Buyer",
            jobFunction: "Approves purchase orders",
            emails: ["jane@acme.com", "jane@example.com"],
            phones: ["+1 555 0100"],
            notes: "Met at expo",
            source: "outlook",
            externalId: "contact-1",
            createdAt: Date.whole(year: 2026, month: 1, day: 5),
            updatedAt: Date.whole(year: 2026, month: 1, day: 6),
            deviceId: "device-1"
        )
        try await db.contacts.save(contact)

        #expect(await db.contacts.contact(contact.id) == contact)
        #expect(await db.contacts.contacts() == [contact])
    }

    @Test func groupsAndTaskLinksRoundTrip() async throws {
        let db = try TestDB.inMemory()
        let customer = ContactGroup(name: "Customers")
        let vip = ContactGroup(name: "VIP")
        try await db.contacts.saveGroup(customer)
        try await db.contacts.saveGroup(vip)

        let jane = Contact(firstName: "Jane", emails: ["jane@acme.com"])
        let bob = Contact(firstName: "Bob", emails: ["bob@acme.com"])
        try await db.contacts.save(jane)
        try await db.contacts.save(bob)
        try await db.contacts.setGroups([customer.id, vip.id], for: jane.id)
        try await db.contacts.setGroups([customer.id], for: bob.id)

        #expect(await db.contacts.groups().map(\.name).sorted() == ["Customers", "VIP"])
        #expect(await db.contacts.contacts(inGroup: customer.id).count == 2)
        #expect(await db.contacts.contacts(inGroup: vip.id).map(\.id) == [jane.id])
        #expect(Set(await db.contacts.groupIds(for: jane.id)) == [customer.id, vip.id])

        let task = WorkItem(title: "Review contract")
        try await db.workItems.save(task)
        try await db.contacts.addContact(jane.id, toTask: task.id)
        try await db.contacts.addContact(bob.id, toTask: task.id)

        #expect(await db.contacts.contacts(forTask: task.id).count == 2)
        #expect(await db.contacts.taskIds(forContact: jane.id) == [task.id])
        try await db.contacts.removeContact(bob.id, fromTask: task.id)
        #expect(await db.contacts.contacts(forTask: task.id).map(\.id) == [jane.id])
    }

    @Test func groupHierarchyRoundTripsAndDeletingAParentReparentsChildren() async throws {
        let db = try TestDB.inMemory()
        let parent = ContactGroup(name: "Customers")
        let child = ContactGroup(name: "VIP", parentId: parent.id)
        try await db.contacts.saveGroup(parent)
        try await db.contacts.saveGroup(child)

        let stored = await db.contacts.groups()
        #expect(stored.first { $0.id == child.id }?.parentId == parent.id)

        try await db.contacts.deleteGroup(parent.id)

        let after = await db.contacts.groups()
        #expect(!after.contains { $0.id == parent.id })
        #expect(after.first { $0.id == child.id }?.parentId == nil)
    }

    @Test func mergeMovesGroupsAndTasksAndSoftDeletesSources() async throws {
        let db = try TestDB.inMemory()
        let group = ContactGroup(name: "Customers")
        try await db.contacts.saveGroup(group)
        var primary = Contact(firstName: "Jane", emails: ["jane@acme.com"])
        let duplicate = Contact(firstName: "J.", emails: ["jane@acme.com"], phones: ["555"])
        try await db.contacts.save(primary)
        try await db.contacts.save(duplicate)
        try await db.contacts.setGroups([group.id], for: duplicate.id)
        let task = WorkItem(title: "Call Jane")
        try await db.workItems.save(task)
        try await db.contacts.addContact(duplicate.id, toTask: task.id)

        let merged = ContactMerger.merge([primary, duplicate], primary: primary)
        try await db.contacts.merge([duplicate.id], into: merged, at: .now)

        #expect(await db.contacts.contact(duplicate.id) == nil)
        #expect(await db.contacts.contact(primary.id)?.phones == ["555"])
        #expect(await db.contacts.contacts(inGroup: group.id).map(\.id) == [primary.id])
        #expect(await db.contacts.contacts(forTask: task.id).map(\.id) == [primary.id])
    }
}

@Test func deleteSoftDeletesAndClearsGroupAndTaskLinks() async throws {
    let db = try TestDB.inMemory()
    let group = ContactGroup(name: "Customers")
    try await db.contacts.saveGroup(group)
    let contact = Contact(firstName: "Jane", emails: ["jane@acme.com"])
    try await db.contacts.save(contact)
    try await db.contacts.setGroups([group.id], for: contact.id)
    let task = WorkItem(title: "Call Jane")
    try await db.workItems.save(task)
    try await db.contacts.addContact(contact.id, toTask: task.id)

    try await db.contacts.delete(contact.id, at: .now)

    #expect(await db.contacts.contact(contact.id) == nil)
    #expect(await db.contacts.contacts().isEmpty)
    #expect(await db.contacts.contacts(inGroup: group.id).isEmpty)
    #expect(await db.contacts.contacts(forTask: task.id).isEmpty)
}

@Test func mergeKeepsAStoredPrimaryFieldTheCallerDidNotSee() async throws {
    let db = try TestDB.inMemory()
    let primary = Contact(
        firstName: "Jane",
        emails: ["jane@acme.com", "newer@acme.com"]
    )
    let duplicate = Contact(firstName: "J.", phones: ["555"])
    try await db.contacts.save(primary)
    try await db.contacts.save(duplicate)

    var stale = primary
    stale.emails = ["jane@acme.com"]
    let callerMerged = ContactMerger.merge([stale, duplicate], primary: stale)
    try await db.contacts.merge([duplicate.id], into: callerMerged, at: .now)

    let stored = try #require(await db.contacts.contact(primary.id))
    #expect(stored.emails.contains("newer@acme.com"))
    #expect(stored.phones == ["555"])
}

@Test func applyImportCommitsGroupsContactsAndAssignmentsTogether() async throws {
    let db = try TestDB.inMemory()
    let group = ContactGroup(name: "Customers")
    let contact = Contact(firstName: "Jane", emails: ["jane@acme.com"])
    let plan = ContactImportPlan(
        contacts: [contact],
        newGroups: [group],
        groupAssignments: [contact.id: [group.id]],
        importedCount: 1
    )

    try await db.contacts.applyImport(plan)

    let stored = try #require(await db.contacts.contact(contact.id))
    #expect(stored.firstName == "Jane")
    #expect(stored.emails == ["jane@acme.com"])
    #expect(await db.contacts.groups().map(\.name) == ["Customers"])
    #expect(await db.contacts.contacts(inGroup: group.id).map(\.id) == [contact.id])
}

@Test func groupMembershipsReturnsOneDictionaryForAllContacts() async throws {
    let db = try TestDB.inMemory()
    let first = Contact(firstName: "Jane", emails: ["jane@acme.com"])
    let second = Contact(firstName: "Bob", emails: ["bob@acme.com"])
    let groupA = ContactGroup(name: "A")
    let groupB = ContactGroup(name: "B")
    try await db.contacts.save(first)
    try await db.contacts.save(second)
    try await db.contacts.saveGroup(groupA)
    try await db.contacts.saveGroup(groupB)
    try await db.contacts.setGroups([groupA.id, groupB.id], for: first.id)

    let memberships = await db.contacts.groupMemberships()

    #expect(Set(memberships[first.id] ?? []) == [groupA.id, groupB.id])
    #expect(memberships[second.id] == nil)
}

@Test func applyImportPreservesExistingGroupMemberships() async throws {
    let db = try TestDB.inMemory()
    let contact = Contact(firstName: "Jane", emails: ["jane@acme.com"])
    let existingGroup = ContactGroup(name: "Existing")
    let importedGroup = ContactGroup(name: "Imported")
    try await db.contacts.save(contact)
    try await db.contacts.saveGroup(existingGroup)
    try await db.contacts.setGroups([existingGroup.id], for: contact.id)

    var updated = contact
    updated.lastName = "Smith"
    let plan = ContactImportPlan(
        contacts: [updated],
        newGroups: [importedGroup],
        groupAssignments: [contact.id: [importedGroup.id]]
    )
    try await db.contacts.applyImport(plan)

    let groupIds = Set(await db.contacts.groupIds(for: contact.id))
    #expect(groupIds == [existingGroup.id, importedGroup.id])
}
