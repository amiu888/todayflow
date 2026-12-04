import SwiftUI
import TodayFlowCore
import TodayFlowDesign

/// "Add link": find a task by typing, filter by status, and see which tasks
/// are already linked or look like duplicates of this one. Mac popover and
/// iPhone sheet. Keyboard on the Mac: type, ↑↓, ↩ to add, esc to close.
public struct LinkPickerView: View {
    let model: DetailViewModel
    let onClose: () -> Void

    @State private var query = ""
    @State private var filter: LinkPickerStatusFilter = .open
    @State private var kind: ItemLink.Kind = .relatesTo
    @State private var selection: UUIDv7?
    @State private var lastAdded: String?
    @FocusState private var fieldFocused: Bool

    public init(model: DetailViewModel, onClose: @escaping () -> Void) {
        self.model = model
        self.onClose = onClose
    }

    private var rows: [LinkPickerRow] { model.linkPickerRows(query: query, filter: filter) }

    public var body: some View {
        let rows = self.rows
        VStack(alignment: .leading, spacing: 10) {
            Picker("Link as", selection: $kind) {
                Text("Related").tag(ItemLink.Kind.relatesTo)
                Text("Blocked by").tag(ItemLink.Kind.blocks)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .accessibilityIdentifier("link-picker-kind")

            searchField(rows)

            Picker("Status", selection: $filter) {
                ForEach(LinkPickerStatusFilter.allCases) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .accessibilityIdentifier("link-picker-status")

            if let duplicate = rows.first(where: { $0.isPossibleDuplicate && !$0.isLinked }) {
                Label("“\(duplicate.item.title)” looks like the same task.", systemImage: "doc.on.doc")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .lineLimit(2)
                    .accessibilityIdentifier("link-picker-duplicate-warning")
            }

            list(rows)

            HStack {
                if let lastAdded {
                    Label("Linked “\(lastAdded)”", systemImage: "checkmark")
                        .font(.caption)
                        .foregroundStyle(.green)
                        .lineLimit(1)
                } else if let error = model.lastError {
                    Text(error).font(.caption).foregroundStyle(.red).lineLimit(2)
                } else {
                    Text(footerHint).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Done", action: onClose)
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(14)
        #if os(macOS)
        .frame(width: 440, height: 460)
        #endif
        .onAppear { fieldFocused = true }
        .task { await model.refreshLinkCandidates() }
        .onEscape(perform: onClose)
        .onChange(of: query) { selection = nil }
        .onChange(of: filter) { selection = nil }
        .accessibilityIdentifier("link-picker")
    }

    private var footerHint: String {
        #if os(macOS)
        "Type to search · #tag · ↑↓ ↩ to add"
        #else
        "Type to search · #tag"
        #endif
    }

    // MARK: Field

    private func searchField(_ rows: [LinkPickerRow]) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("Search tasks", text: $query)
                .textFieldStyle(.plain)
                .focused($fieldFocused)
                .autocorrectionDisabled()
                .onSubmit { add(highlighted(in: rows)) }
                #if os(macOS)
                .onKeyPress(.downArrow) { move(1, in: rows); return .handled }
                .onKeyPress(.upArrow) { move(-1, in: rows); return .handled }
                #endif
                .accessibilityIdentifier("link-picker-search")
            if !query.isEmpty {
                Button {
                    query = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .help("Clear")
            }
        }
        .padding(8)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.secondary.opacity(0.12))
        )
    }

    // MARK: List

    @ViewBuilder
    private func list(_ rows: [LinkPickerRow]) -> some View {
        if rows.isEmpty {
            VStack(spacing: 6) {
                Spacer()
                Text(query.isEmpty ? "No \(filter == .all ? "" : filter.label.lowercased() + " ")tasks." : "No tasks match “\(query)”.")
                    .foregroundStyle(.secondary)
                if filter != .all {
                    Button("Show all") { filter = .all }
                        .linkButtonStyle()
                }
                Spacer()
            }
            .frame(maxWidth: .infinity)
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        if query.isEmpty, rows.contains(where: { $0.reason != nil }) {
                            Text("Suggested first").font(.caption2).foregroundStyle(.secondary)
                                .padding(.horizontal, 6)
                        }
                        ForEach(rows) { row in
                            rowView(row, highlighted: row.id == highlighted(in: rows)?.id)
                                .id(row.id)
                        }
                    }
                }
                .onChange(of: selection) {
                    if let selection { proxy.scrollTo(selection) }
                }
            }
        }
    }

    private func rowView(_ row: LinkPickerRow, highlighted: Bool) -> some View {
        Button {
            add(row)
        } label: {
            HStack(spacing: 8) {
                Image(systemName: row.item.status.symbolName)
                    .foregroundStyle(row.item.status.isTerminal ? Color.secondary : Color.accentColor)
                VStack(alignment: .leading, spacing: 1) {
                    Text(row.item.title)
                        .lineLimit(1)
                        .strikethrough(row.item.status.isComplete)
                        .foregroundStyle(row.isLinked ? .secondary : .primary)
                    detailLine(row)
                }
                Spacer(minLength: 4)
                if let linkedAs = row.linkedAs {
                    badge(linkedAs, systemImage: "link", color: .secondary)
                } else if row.isPossibleDuplicate {
                    badge("Duplicate?", systemImage: "doc.on.doc", color: .orange)
                }
            }
            .padding(.vertical, 5)
            .padding(.horizontal, 6)
            .contentShape(Rectangle())
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(highlighted ? Color.accentColor.opacity(0.18) : .clear)
            )
        }
        .buttonStyle(.plain)
        .disabled(row.isLinked || model.isSaving)
        .help(row.isLinked ? "Already linked as \(row.linkedAs ?? "")" : "Link this task")
        .accessibilityIdentifier("link-picker-row")
    }

    private func detailLine(_ row: LinkPickerRow) -> some View {
        var parts = [row.item.status.label, "due " + row.item.endAt.formatted(.dateTime.month(.abbreviated).day())]
        if let reason = row.reason { parts.append(reason) }
        return Text(parts.joined(separator: " · "))
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
    }

    private func badge(_ text: String, systemImage: String, color: Color) -> some View {
        Label(text, systemImage: systemImage)
            .font(.caption2.weight(.medium))
            .foregroundStyle(color)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Capsule().stroke(color.opacity(0.5)))
    }

    // MARK: Actions

    /// The row ↩ adds: the arrow-key choice, else the first one not yet linked.
    private func highlighted(in rows: [LinkPickerRow]) -> LinkPickerRow? {
        if let selection, let row = rows.first(where: { $0.id == selection }) { return row }
        return rows.first { !$0.isLinked }
    }

    private func move(_ step: Int, in rows: [LinkPickerRow]) {
        let open = rows.filter { !$0.isLinked }
        guard !open.isEmpty else { return }
        let current = highlighted(in: rows).flatMap { row in open.firstIndex { $0.id == row.id } } ?? 0
        selection = open[min(max(current + step, 0), open.count - 1)].id
    }

    private func add(_ row: LinkPickerRow?) {
        guard let row, !row.isLinked else { return }
        let kind = self.kind
        Task {
            await model.addLink(to: row.item.id, kind: kind)
            if model.linkedAs[row.item.id] != nil {
                lastAdded = row.item.title
                selection = nil
            } else {
                lastAdded = nil
            }
        }
    }
}
