#if os(iOS)
import SwiftUI
import TodayFlowCore
import TodayFlowDesign
import TodayFlowFeatures

/// Everything done on one day, newest first; a tap opens the task.
struct PhoneLogView: View {
    private let environment: PhoneEnvironment
    @State private var model: ActivityLogModel
    @State private var path: [UUIDv7] = []
    @Environment(\.dismiss) private var dismiss

    init(environment: PhoneEnvironment) {
        self.environment = environment
        _model = State(initialValue: ActivityLogModel(
            activities: environment.activities,
            repository: environment.workItems,
            calendar: environment.workCalendar.calendar
        ))
    }

    var body: some View {
        NavigationStack(path: $path) {
            List {
                Section { dayBar }
                Section {
                    ForEach(model.shown) { entry in
                        if entry.canOpen {
                            NavigationLink(value: entry.event.itemId) { row(entry) }
                        } else {
                            row(entry)
                        }
                    }
                } header: {
                    Text("^[\(model.shown.count) action](inflect: true)")
                }
            }
            .listStyle(.insetGrouped)
            .overlay {
                if model.hasLoaded, model.shown.isEmpty {
                    ContentUnavailableView(
                        "Nothing logged",
                        systemImage: "list.bullet.clipboard",
                        description: Text(model.filter == .all
                            ? "Nothing was done on this day."
                            : "Try another filter.")
                    )
                    .allowsHitTesting(false)
                }
            }
            .navigationTitle("Log")
            .navigationBarTitleDisplayMode(.inline)
            .navigationDestination(for: UUIDv7.self) { id in
                PhoneTaskDestination(id: id, environment: environment)
            }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Menu("Filter", systemImage: model.filter == .all
                        ? "line.3.horizontal.decrease"
                        : "line.3.horizontal.decrease.circle.fill"
                    ) {
                        Picker("Show", selection: $model.filter) {
                            ForEach(ActivityLogFilter.allCases) { filter in
                                Text("\(filter.label) (\(model.count(filter)))").tag(filter)
                            }
                        }
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            // Back from a task, the log has what was just done there.
            .task(id: path) { await model.load() }
            .refreshable { await model.load() }
            .onReceive(NotificationCenter.default.publisher(for: TodayFlowEvents.itemsChanged)) { _ in
                Task { await model.load() }
            }
        }
    }

    private var dayBar: some View {
        HStack {
            Button("Previous day", systemImage: "chevron.left") {
                Task { await model.shiftDay(by: -1) }
            }
            Spacer()
            DatePicker("Day", selection: Binding(
                get: { model.day },
                set: { date in Task { await model.show(date) } }
            ), in: ...Date.now, displayedComponents: .date)
                .labelsHidden()
            Spacer()
            Button("Next day", systemImage: "chevron.right") {
                Task { await model.shiftDay(by: 1) }
            }
            .disabled(model.isToday)
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
    }

    private func row(_ entry: ActivityLogModel.Entry) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: entry.event.kind.logSymbol)
                .foregroundStyle(entry.event.kind.logColor)
                .frame(width: 22)
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.text)
                if entry.showsTitle {
                    Text(entry.taskTitle).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                }
                HStack(spacing: 4) {
                    Text(entry.event.occurredAt, format: .dateTime.hour().minute())
                    if !entry.canOpen { Text("· Deleted task") }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
    }
}
#endif
