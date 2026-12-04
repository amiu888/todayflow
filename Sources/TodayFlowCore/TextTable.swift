import Foundation

/// Tables inside note text: Markdown pipe tables are shown as a grid, and rows
/// copied from Excel, Numbers or a web page (tab-separated) become one.
public enum TextTable {
    public enum Alignment: Sendable, Hashable { case leading, center, trailing }

    public struct Table: Sendable, Hashable {
        public var header: [String]
        public var alignments: [Alignment]
        public var rows: [[String]]

        public init(header: [String], alignments: [Alignment]? = nil, rows: [[String]]) {
            self.header = header
            self.alignments = alignments ?? Array(repeating: .leading, count: header.count)
            self.rows = rows
        }

        /// The table as Markdown, cells padded so it also reads well as text.
        public var markdown: String {
            let columns = header.count
            func cells(_ row: [String]) -> [String] {
                (0..<columns).map { $0 < row.count ? row[$0].replacingOccurrences(of: "|", with: "\\|") : "" }
            }
            let all = [cells(header)] + rows.map(cells)
            let widths = (0..<columns).map { column in max(3, all.map { $0[column].count }.max() ?? 3) }
            func line(_ row: [String]) -> String {
                // Pad by characters; `padding(toLength:)` counts UTF-16 units and
                // would cut an emoji in half.
                "| " + row.enumerated().map { $1 + String(repeating: " ", count: max(0, widths[$0] - $1.count)) }
                    .joined(separator: " | ") + " |"
            }
            let rule = "| " + (0..<columns).map { column -> String in
                let dashes = String(repeating: "-", count: widths[column])
                switch alignments[safe: column] ?? .leading {
                case .leading: return dashes
                case .center: return ":" + dashes.dropFirst(2) + ":"
                case .trailing: return dashes.dropLast() + ":"
                }
            }.joined(separator: " | ") + " |"
            return ([line(all[0]), rule] + all.dropFirst().map(line)).joined(separator: "\n")
        }
    }

    public enum Block: Sendable, Hashable {
        case text(String)
        case table(Table)
    }

    // MARK: Reading Markdown

    /// Splits text into plain parts and Markdown pipe tables (a header row, a
    /// `---` rule, then rows).
    public static func blocks(in text: String) -> [Block] {
        let lines = text.components(separatedBy: "\n")
        var blocks: [Block] = []
        var plain: [String] = []
        var index = 0

        func flushPlain() {
            let joined = plain.joined(separator: "\n").trimmingCharacters(in: .newlines)
            if !joined.isEmpty { blocks.append(.text(joined)) }
            plain = []
        }

        while index < lines.count {
            if index + 1 < lines.count,
               let header = pipeCells(lines[index]),
               let alignments = ruleAlignments(lines[index + 1]),
               alignments.count == header.count
            {
                var rows: [[String]] = []
                var next = index + 2
                while next < lines.count, let cells = pipeCells(lines[next]) {
                    rows.append(cells)
                    next += 1
                }
                flushPlain()
                blocks.append(.table(Table(header: header, alignments: alignments, rows: rows)))
                index = next
            } else {
                plain.append(lines[index])
                index += 1
            }
        }
        flushPlain()
        return blocks
    }

    public static func containsTable(_ text: String) -> Bool {
        blocks(in: text).contains { if case .table = $0 { return true } else { return false } }
    }

    /// `| a | b |` or `a | b` → ["a", "b"]. Nil for a line with no pipe.
    static func pipeCells(_ line: String) -> [String]? {
        var trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.contains("|") else { return nil }
        if trimmed.hasPrefix("|") { trimmed.removeFirst() }
        if trimmed.hasSuffix("|"), !trimmed.hasSuffix("\\|") { trimmed.removeLast() }
        // As in GitHub tables, only `\|` is an escape; every other backslash
        // is kept (a Windows path like C:\Users stays as typed).
        var cells: [String] = []
        var current = ""
        let characters = Array(trimmed)
        var index = 0
        while index < characters.count {
            let character = characters[index]
            if character == "\\", index + 1 < characters.count, characters[index + 1] == "|" {
                current.append("|")
                index += 2
                continue
            }
            if character == "|" {
                cells.append(current.trimmingCharacters(in: .whitespaces))
                current = ""
            } else {
                current.append(character)
            }
            index += 1
        }
        cells.append(current.trimmingCharacters(in: .whitespaces))
        return cells
    }

    /// `|---|:---:|---:|` → alignments; nil when the line isn't a rule.
    static func ruleAlignments(_ line: String) -> [Alignment]? {
        guard let cells = pipeCells(line), !cells.isEmpty else { return nil }
        var result: [Alignment] = []
        for cell in cells {
            let core = cell.trimmingCharacters(in: CharacterSet(charactersIn: ":"))
            guard !core.isEmpty, core.allSatisfy({ $0 == "-" }) else { return nil }
            switch (cell.hasPrefix(":"), cell.hasSuffix(":")) {
            case (true, true): result.append(.center)
            case (false, true): result.append(.trailing)
            default: result.append(.leading)
            }
        }
        return result
    }

    // MARK: Pasted rows

    /// Rewrites every block of tab-separated rows (2 or more lines, 2 or more
    /// columns) as a Markdown table; the first row is the header. Other text
    /// is left alone. Returns the text unchanged when there is nothing to do.
    public static func convertingTabSeparatedRows(in text: String) -> String {
        guard text.contains("\t") else { return text }
        let lines = text.components(separatedBy: "\n").map { $0.hasSuffix("\r") ? String($0.dropLast()) : $0 }
        var output: [String] = []
        var run: [[String]] = []

        func flush() {
            if run.count >= 2 {
                let columns = run.map(\.count).max() ?? 0
                let rows = run.map { $0 + Array(repeating: "", count: columns - $0.count) }
                let trailing = (0..<columns).map { column in
                    rows.dropFirst().allSatisfy { isNumber($0[column]) } && rows.count > 1
                }
                output.append(Table(
                    header: rows[0],
                    alignments: trailing.map { $0 ? .trailing : .leading },
                    rows: Array(rows.dropFirst())
                ).markdown)
            } else {
                output.append(contentsOf: run.map { $0.joined(separator: "\t") })
            }
            run = []
        }

        for line in lines {
            let cells = line.components(separatedBy: "\t").map { $0.trimmingCharacters(in: .whitespaces) }
            if cells.count >= 2 {
                run.append(cells)
            } else {
                flush()
                output.append(line)
            }
        }
        flush()
        return output.joined(separator: "\n")
    }

    private static func isNumber(_ text: String) -> Bool {
        !text.isEmpty && Double(text.replacingOccurrences(of: ",", with: "")) != nil
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}
