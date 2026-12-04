import SwiftUI
import TodayFlowCore
import TodayFlowDesign

/// Note text with inline Markdown (bold, links) and Markdown tables drawn as
/// a grid. A wide table scrolls sideways instead of squeezing its columns.
public struct NoteTextView: View {
    let text: String
    var font: Font = .body

    public init(_ text: String, font: Font = .body) {
        self.text = text
        self.font = font
    }

    public var body: some View {
        let blocks = TextTable.blocks(in: text)
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                switch block {
                case let .text(text):
                    Text(Self.inline(text))
                        .font(font)
                        .lineSpacing(3)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                case let .table(table):
                    tableView(table)
                }
            }
        }
    }

    static func inline(_ text: String) -> AttributedString {
        (try? AttributedString(
            markdown: text,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        )) ?? AttributedString(text)
    }

    private func tableView(_ table: TextTable.Table) -> some View {
        ScrollView(.horizontal, showsIndicators: true) {
            Grid(alignment: .leading, horizontalSpacing: 0, verticalSpacing: 0) {
                GridRow {
                    ForEach(table.header.indices, id: \.self) { column in
                        cell(table.header[column], table: table, column: column)
                            .font(.callout.weight(.semibold))
                    }
                }
                .background(DesignTokens.Palette.surfaceRaised)
                ForEach(table.rows.indices, id: \.self) { row in
                    Divider().gridCellUnsizedAxes(.horizontal)
                    GridRow {
                        ForEach(table.header.indices, id: \.self) { column in
                            cell(column < table.rows[row].count ? table.rows[row][column] : "",
                                 table: table, column: column)
                                .font(.callout)
                        }
                    }
                    .background(row.isMultiple(of: 2) ? Color.clear : DesignTokens.Palette.surface.opacity(0.5))
                }
            }
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .stroke(DesignTokens.Palette.hairline)
            )
            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            .textSelection(.enabled)
        }
        .accessibilityLabel("Table, \(table.rows.count) rows, \(table.header.count) columns")
    }

    private func cell(_ text: String, table: TextTable.Table, column: Int) -> some View {
        let alignment: Alignment
        switch table.alignments.indices.contains(column) ? table.alignments[column] : .leading {
        case .leading: alignment = .leading
        case .center: alignment = .center
        case .trailing: alignment = .trailing
        }
        return Text(Self.inline(text))
            .lineLimit(3)
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .frame(maxWidth: .infinity, alignment: alignment)
            .gridColumnAlignment(alignment.horizontal)
    }
}
