#if canImport(AppKit)
import AppKit
import Foundation
import Testing
import UniformTypeIdentifiers
@testable import TodayFlowFeatures
@testable import TodayFlowMac
import TodayFlowRecognition

/// Outlook for Mac drags a message as a promised `.eml` file of type
/// `com.apple.mail.email`, with no file URL, link or text beside it.
@MainActor
struct OutlookPromiseDropTests {
    static let eml = """
    From: Maria <maria@example.com>
    To: me@example.com
    Subject: Invoice for November
    Date: Thu, 3 Dec 2026 09:00:00 +0000
    Content-Type: text/plain; charset=utf-8

    Hi, can you send the invoice by Friday?
    """

    /// A provider like Outlook's: only a file representation of the email.
    private func outlookProvider() throws -> (NSItemProvider, URL) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("OutlookDrop-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent("Invoice for November.eml")
        try Self.eml.write(to: file, atomically: true, encoding: .utf8)
        let provider = NSItemProvider()
        provider.registerFileRepresentation(
            forTypeIdentifier: "com.apple.mail.email", fileOptions: [], visibility: .all
        ) { completion in
            completion(file, false, nil)
            return nil
        }
        return (provider, directory)
    }

    @Test func theDropZoneAcceptsAnOutlookMessage() throws {
        let (provider, directory) = try outlookProvider()
        defer { try? FileManager.default.removeItem(at: directory) }
        #expect(CaptureDropTypes.supported.contains { provider.hasItemConformingToTypeIdentifier($0.identifier) })
    }

    @Test func anOutlookMessageLoadsAsAnEmailFile() async throws {
        let (provider, directory) = try outlookProvider()
        defer { try? FileManager.default.removeItem(at: directory) }
        let objects = await DroppedObjectLoader().load(from: [provider])
        let object = try #require(objects.first)
        #expect(object.fileURL?.pathExtension == "eml")
        #expect(object.fileData.flatMap { String(data: $0, encoding: .utf8) }?.contains("Invoice for November") == true)
    }

    @Test func anOutlookMessageBecomesAnEmailTitledBySubject() async throws {
        let (provider, directory) = try outlookProvider()
        defer { try? FileManager.default.removeItem(at: directory) }
        let object = try #require(await DroppedObjectLoader().load(from: [provider]).first)
        let recognized = RecognitionPipeline.standard.recognize(object)
        #expect(recognized.type == .email)
        #expect(recognized.suggestedTitle == "Invoice for November")
    }
}
#endif
