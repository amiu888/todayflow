import Foundation
import Testing
@testable import TodayFlowCore

struct TextTableTests {
    @Test func readsAMarkdownTableWithAlignment() {
        let text = """
        Certs to renew:
        | Application | EntityID / AppID | App CI | Expires |
        |---|---|---:|---|
        | ISCI Builder | iscibuilder | 7011214 | 12/19/2026 |
        | Writer/Director | writerdirector-stg | 7021276 | 01/29/2027 |
        Done by Friday.
        """
        let blocks = TextTable.blocks(in: text)
        #expect(blocks.count == 3)
        #expect(blocks.first == .text("Certs to renew:"))
        guard case let .table(table) = blocks[1] else { Issue.record("no table"); return }
        #expect(table.header == ["Application", "EntityID / AppID", "App CI", "Expires"])
        #expect(table.alignments == [.leading, .leading, .trailing, .leading])
        #expect(table.rows[1] == ["Writer/Director", "writerdirector-stg", "7021276", "01/29/2027"])
        #expect(blocks.last == .text("Done by Friday."))
    }

    @Test func textWithPipesButNoRuleIsNotATable() {
        #expect(TextTable.blocks(in: "a | b\nc | d") == [.text("a | b\nc | d")])
        #expect(!TextTable.containsTable("Use A|B testing"))
    }

    @Test func pastedTabSeparatedRowsBecomeATable() {
        let pasted = "SN AppID\tApp Name\tEnv\tCert status\n7011214\tISCI Builder\tStage\tUpdate Required\n7011214\tISCI Builder\tProd\tUpdate Required"
        let converted = TextTable.convertingTabSeparatedRows(in: "Renew these:\n" + pasted + "\nThanks")
        let blocks = TextTable.blocks(in: converted)
        #expect(blocks.count == 3)
        guard case let .table(table) = blocks[1] else { Issue.record("no table"); return }
        #expect(table.header == ["SN AppID", "App Name", "Env", "Cert status"])
        #expect(table.rows.count == 2)
        #expect(table.rows[1][2] == "Prod")
        #expect(table.alignments[0] == .trailing, "numbers line up on the right")
    }

    @Test func aSingleTabbedLineAndPlainTextAreLeftAlone() {
        #expect(TextTable.convertingTabSeparatedRows(in: "a\tb") == "a\tb")
        #expect(TextTable.convertingTabSeparatedRows(in: "hello\nworld") == "hello\nworld")
    }

    @Test func shortRowsArePaddedAndPipesEscaped() {
        let converted = TextTable.convertingTabSeparatedRows(in: "A\tB\tC\n1\tx|y")
        guard case let .table(table)? = TextTable.blocks(in: converted).first else { Issue.record("no table"); return }
        #expect(table.rows == [["1", "x|y", ""]])
    }

    /// Found by CorePropertyTests: backslashes were read as escapes and dropped.
    @Test func windowsPathsKeepTheirBackslashes() {
        let pasted = "Name\tPath\nShared\tC:\\Users\\me\\"
        guard case let .table(table)? = TextTable.blocks(in: TextTable.convertingTabSeparatedRows(in: pasted)).first
        else { Issue.record("no table"); return }
        #expect(table.rows == [["Shared", "C:\\Users\\me\\"]])
    }

    /// Found by CorePropertyTests: padding cut an emoji in half.
    @Test func emojiCellsAreNotCutInHalf() {
        let table = TextTable.Table(header: ["a", "b"], rows: [["x", "|😀"]])
        #expect(TextTable.blocks(in: table.markdown) == [.table(table)])
    }
}
