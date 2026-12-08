import Foundation
import Testing
import TodayFlowRecognition

@Suite("SharePoint drops")
struct SharePointTests {
    private func ref(_ string: String) throws -> SharePointReference {
        let url = try #require(URL(string: string))
        return try #require(SharePointReference(url: url))
    }

    @Test func libraryViewWithFolderId() throws {
        let item = try ref(
            "https://contoso.sharepoint.com/sites/Finance/Shared%20Documents/Forms/AllItems.aspx?id=%2Fsites%2FFinance%2FShared%20Documents%2FBudget%202027&viewid=abc"
        )
        #expect(item.kind == .folder)
        #expect(item.name == "Budget 2027")
        #expect(item.site == "Finance")
    }

    @Test func libraryViewWithoutIdIsTheLibrary() throws {
        let item = try ref("https://contoso.sharepoint.com/sites/Finance/Shared%20Documents/Forms/AllItems.aspx")
        #expect(item.kind == .folder)
        #expect(item.name == "Shared Documents")
    }

    @Test func directFolderAndFilePaths() throws {
        let folder = try ref("https://contoso.sharepoint.com/teams/Ops/Shared%20Documents/Runbooks/Network")
        #expect(folder.kind == .folder)
        #expect(folder.name == "Network")
        #expect(folder.site == "Ops")
        let file = try ref("https://contoso.sharepoint.com/sites/Ops/Shared%20Documents/Plan%20v2.xlsx")
        #expect(file.kind == .file)
        #expect(file.name == "Plan v2.xlsx")
    }

    @Test func sharingLinks() throws {
        let folder = try ref("https://contoso.sharepoint.com/:f:/s/Finance/EhAbCdEf123?e=xyz")
        #expect(folder.kind == .folder)
        #expect(folder.name == nil)
        #expect(folder.site == "Finance")
        let word = try ref("https://contoso.sharepoint.com/:w:/r/sites/Finance/Shared%20Documents/Memo.docx?d=w1&csf=1")
        #expect(word.kind == .file)
        #expect(word.name == "Memo.docx")
        let full = try ref("https://contoso.sharepoint.com/:f:/r/sites/Finance/Shared%20Documents/Budget%202027?csf=1&web=1")
        #expect(full.kind == .folder)
        #expect(full.name == "Budget 2027")
    }

    @Test func officeOnlineDocument() throws {
        let item = try ref(
            "https://contoso.sharepoint.com/:x:/r/sites/Finance/_layouts/15/Doc.aspx?sourcedoc=%7BABC%7D&file=Forecast.xlsx&action=default"
        )
        #expect(item.kind == .file)
        #expect(item.name == "Forecast.xlsx")
    }

    @Test func oneDriveFolder() throws {
        let item = try ref(
            "https://contoso-my.sharepoint.com/my?id=%2Fpersonal%2Fann%5Fcontoso%5Fcom%2FDocuments%2FTrips"
        )
        #expect(item.kind == .folder)
        #expect(item.name == "Trips")
        #expect(item.site == "OneDrive")
    }

    @Test func sitesAndPages() throws {
        let site = try ref("https://contoso.sharepoint.com/sites/Finance")
        #expect(site.kind == .site)
        #expect(site.name == "Finance")
        let page = try ref("https://contoso.sharepoint.com/sites/Finance/SitePages/Home.aspx")
        #expect(page.kind == .page)
        #expect(page.name == "Home")
    }

    @Test func otherHostsAreNotSharePoint() throws {
        let url = try #require(URL(string: "https://example.com/sites/Finance/Shared%20Documents/A"))
        #expect(SharePointReference(url: url) == nil)
        let lookalike = try #require(URL(string: "https://sharepoint.com.evil.example/sites/A"))
        #expect(SharePointReference(url: lookalike) == nil)
    }

    @Test func findsALinkInDraggedText() throws {
        let text = "Budget 2027\nhttps://contoso.sharepoint.com/:f:/s/Finance/EhAbCdEf123"
        #expect(SharePointReference.firstURL(in: text)?.host() == "contoso.sharepoint.com")
        #expect(SharePointReference.firstURL(in: "nothing here https://example.com") == nil)
    }

    @Test func recognizerTitlesAFolderLink() throws {
        let url = try #require(URL(string:
            "https://contoso.sharepoint.com/sites/Finance/Shared%20Documents/Forms/AllItems.aspx?id=%2Fsites%2FFinance%2FShared%20Documents%2FBudget%202027"
        ))
        let object = DroppedObject(url: url, sourceApp: "chrome", uti: .url)
        let pipeline = RecognitionPipeline.standard
        let recognized = pipeline.recognize(object)
        #expect(recognized.type == .url)
        #expect(recognized.suggestedTitle == "Budget 2027")
        #expect(recognized.displayName == "Budget 2027")
        #expect(recognized.metadata[MetadataKeys.sharePointKind] == "folder")
        #expect(recognized.metadata[MetadataKeys.sharePointSite] == "Finance")
        #expect(recognized.metadata[MetadataKeys.link] == url.absoluteString)
    }

    @Test func recognizerUsesTheLinkTextWhenTheLinkHasNoName() throws {
        let url = try #require(URL(string: "https://contoso.sharepoint.com/:f:/s/Finance/EhAbCdEf123"))
        var object = DroppedObject(url: url, sourceApp: "edge", uti: .url)
        object.text = "Budget 2027"
        let recognized = RecognitionPipeline.standard.recognize(object)
        #expect(recognized.suggestedTitle == "Budget 2027")

        let bare = DroppedObject(url: url, sourceApp: "edge", uti: .url)
        #expect(RecognitionPipeline.standard.recognize(bare).suggestedTitle == "Finance folder")
    }

    @Test func syncedSharePointFolderNamesTheSite() {
        let path = "/Users/ann/Library/CloudStorage/OneDrive-SharedLibraries-Contoso/Finance - Documents/Budget 2027"
        let object = DroppedObject(fileURL: URL(fileURLWithPath: path, isDirectory: true), isDirectory: true)
        let recognized = RecognitionPipeline.standard.recognize(object)
        #expect(recognized.type == .folder)
        #expect(recognized.suggestedTitle == "Budget 2027")
        #expect(recognized.metadata[MetadataKeys.sharePointSite] == "Finance - Documents")
    }
}
