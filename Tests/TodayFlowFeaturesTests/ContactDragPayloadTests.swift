#if canImport(AppKit)
import AppKit
import Testing
import UniformTypeIdentifiers
import TodayFlowCore
import TodayFlowFeatures

@Suite("Contact drag payload")
@MainActor
struct ContactDragPayloadTests {
    @Test func roundTripsWithoutSourceGroup() throws {
        let id = UUIDv7.new()
        let decoded = try #require(
            ContactDragPayload.decode(id.uuid.uuidString)
        )
        #expect(decoded.contactId == id)
        #expect(decoded.sourceGroupId == nil)
    }

    @Test func roundTripsWithSourceGroup() throws {
        let id = UUIDv7.new()
        let group = UUIDv7.new()
        let decoded = try #require(
            ContactDragPayload.decode("\(id.uuid.uuidString)|\(group.uuid.uuidString)")
        )
        #expect(decoded.contactId == id)
        #expect(decoded.sourceGroupId == group)
    }

    @Test func rejectsMalformedPayload() {
        #expect(ContactDragPayload.decode("not-a-uuid") == nil)
        #expect(ContactDragPayload.decode("") == nil)
    }

    @Test func providerUsesTheInternalContactType() {
        let payload = ContactDragPayload(
            contactId: .new(),
            sourceGroupId: .new()
        )
        #expect(
            payload.itemProvider().hasItemConformingToTypeIdentifier(
                UTType.todayFlowContact.identifier
            )
        )
    }

    @Test func loadAllReadsInternalProviders() async {
        let id = UUIDv7.new()
        let group = UUIDv7.new()
        let provider = NSItemProvider(
            item: "\(id.uuid.uuidString)|\(group.uuid.uuidString)" as NSString,
            typeIdentifier: UTType.todayFlowContact.identifier
        )
        let payloads = await ContactDragPayload.loadAll(from: [provider])
        #expect(payloads.count == 1)
        #expect(payloads.first?.contactId == id)
        #expect(payloads.first?.sourceGroupId == group)
    }

    // A real drag goes through the drag pasteboard, and the drop gets the
    // payload back as bytes, not as the string the drag started with. Reading
    // only strings made every drop onto a group find nothing.
    @Test func loadAllReadsWhatTheDragPasteboardHandsBack() async throws {
        let payload = ContactDragPayload(contactId: .new(), sourceGroupId: .new())
        let type = UTType.todayFlowContact.identifier
        let source = payload.itemProvider()
        let bytes: Data? = await withCheckedContinuation { continuation in
            _ = source.loadDataRepresentation(forTypeIdentifier: type) { data, _ in
                continuation.resume(returning: data)
            }
        }
        let data = try #require(bytes)
        let dropped = NSItemProvider()
        dropped.registerDataRepresentation(forTypeIdentifier: type, visibility: .all) { completion in
            completion(data, nil)
            return nil
        }

        #expect(await ContactDragPayload.loadAll(from: [dropped]) == [payload])
    }

    // Seen in the running app: the drop hands back a file that holds the bytes.
    @Test func payloadReadsATemporaryFile() throws {
        let payload = ContactDragPayload(contactId: .new(), sourceGroupId: .new())
        let url = URL.temporaryDirectory.appendingPathComponent("contact-drag-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: url) }
        let text = "\(payload.contactId.uuid.uuidString)|\(payload.sourceGroupId!.uuid.uuidString)"
        try Data(text.utf8).write(to: url)

        #expect(ContactDragPayload.payload(from: url) == payload)
        #expect(ContactDragPayload.payload(from: URL(fileURLWithPath: "/nonexistent/contact")) == nil)
    }

    // Builds before this fix put an archived string on the pasteboard.
    @Test func loadAllReadsAnArchivedString() async throws {
        let payload = ContactDragPayload(contactId: .new(), sourceGroupId: nil)
        let type = UTType.todayFlowContact.identifier
        let archived = try NSKeyedArchiver.archivedData(
            withRootObject: payload.contactId.uuid.uuidString as NSString,
            requiringSecureCoding: true
        )
        let dropped = NSItemProvider()
        dropped.registerDataRepresentation(forTypeIdentifier: type, visibility: .all) { completion in
            completion(archived, nil)
            return nil
        }

        #expect(await ContactDragPayload.loadAll(from: [dropped]) == [payload])
    }
}
#endif
