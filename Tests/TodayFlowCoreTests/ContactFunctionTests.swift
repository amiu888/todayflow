import Foundation
import Testing
import TodayFlowCore

/// The "Function" field: what the person does for you (DBA, approver,
/// vendor contact…), separate from their job title.
@Suite("Contact function field")
struct ContactFunctionTests {
    @Test func searchFindsAContactByFunction() {
        let contact = Contact(firstName: "Ben", jobTitle: "Engineer", jobFunction: "Database approvals")
        #expect(contact.searchText.contains("database approvals"))
    }

    @Test func vCardRoleBecomesTheFunction() {
        let vcard = """
            BEGIN:VCARD
            VERSION:3.0
            N:Okafor;Ben;;;
            TITLE:Senior Engineer
            ROLE:Database approvals
            EMAIL:ben@example.com
            END:VCARD
            """
        let contact = VCardParser.parse(vcard, source: "vcard").first
        #expect(contact?.jobTitle == "Senior Engineer")
        #expect(contact?.jobFunction == "Database approvals")
    }

    @Test func csvFunctionColumnIsRead() {
        let csv = """
            First Name,Last Name,Job Title,Function,E-mail Address
            Ben,Okafor,Senior Engineer,Database approvals,ben@example.com
            """
        let contact = CSVContactParser.parse(csv, source: "csv").first
        #expect(contact?.jobTitle == "Senior Engineer")
        #expect(contact?.jobFunction == "Database approvals")
    }

    @Test func importedContactKeepsATrimmedFunction() {
        let imported = ImportedContact(firstName: "Ben", jobFunction: "  Approver ", source: "csv")
        #expect(imported.contact(deviceId: "d", at: .now).jobFunction == "Approver")
    }

    @Test func importFilterMatchesTheFunction() {
        let record = ImportedContact(firstName: "Ben", jobFunction: "Approver", source: "csv")
        #expect(ContactImportFilter(query: "approver").matches(record))
    }

    @Test func mergeFillsAnEmptyFunction() {
        let primary = Contact(firstName: "Ben", emails: ["ben@example.com"])
        let other = Contact(firstName: "Ben", jobFunction: "Approver", emails: ["ben@example.com"])
        #expect(ContactMerger.merge([primary, other], primary: primary).jobFunction == "Approver")
    }

    @Test func compareDraftOffersTheFunction() {
        let existing = Contact(firstName: "Ben", jobFunction: "Approver")
        let dropped = Contact(firstName: "Ben", jobFunction: "Vendor contact")
        var draft = ContactMergeDraft(existing: existing, dropped: dropped)
        #expect(draft.conflicts.contains(.jobFunction))
        #expect(ContactMergeDraft.Field.jobFunction.label == "Function")
        draft.choices[.jobFunction] = .dropped
        #expect(draft.merged(at: .now).jobFunction == "Vendor contact")
        #expect(draft.replaced(at: .now).jobFunction == "Vendor contact")
    }
}
