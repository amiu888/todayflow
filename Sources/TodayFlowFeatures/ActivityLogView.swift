#if os(macOS)
import AppKit
import Foundation
import SwiftUI
import TodayFlowCore
import TodayFlowDesign

public struct ActivityLogView: View {
    private let model: ActivityLogModel

    public init(model: ActivityLogModel) {
        self.model = model
    }

    public var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            content
        }
        .frame(minWidth: 480, minHeight: 380)
        .background(DesignTokens.Palette.background)
        .tint(DesignTokens.Palette.accent)
        .task {
            // Actions in other windows appear while the log stays open.
            while !Task.isCancelled {
                await model.load()
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    private var header: some View {
        @Bindable var model = model
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Label("Log", systemImage: "list.bullet.clipboard")
                    .font(.title3.weight(.semibold))
                Spacer()
                Button("Previous day", systemImage: "chevron.left") {
                    Task { await model.shiftDay(by: -1) }
                }
                .labelStyle(.iconOnly)
                .help("Previous day")
                DatePicker("Day", selection: Binding(
                    get: { model.day },
                    set: { date in Task { await model.show(date) } }
                ), in: ...Date.now, displayedComponents: .date)
                    .labelsHidden()
                Button("Next day", systemImage: "chevron.right") {
                    Task { await model.shiftDay(by: 1) }
                }
                .labelStyle(.iconOnly)
                .disabled(model.isToday)
                .help("Next day")
                Button("Today") { Task { await model.show(.now) } }
                    .disabled(model.isToday)
            }
            Picker("Show", selection: $model.filter) {
                ForEach(ActivityLogFilter.allCases) { filter in
                    Text("\(filter.label)  \(model.count(filter))").tag(filter)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .accessibilityIdentifier("log-filter")
        }
        .padding(16)
    }

    @ViewBuilder
    private var content: some View {
        if !model.hasLoaded {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if model.shown.isEmpty {
            ContentUnavailableView(
                "Nothing logged",
                systemImage: "list.bullet.clipboard",
                description: Text(model.filter == .all
                    ? "Nothing was done on this day."
                    : "Try another filter.")
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVStack(spacing: 4) {
                    ForEach(model.shown) { row($0) }
                }
                .padding(12)
            }
        }
    }

    private func row(_ entry: ActivityLogModel.Entry) -> some View {
        Button { model.open(entry) } label: {
            HStack(spacing: 10) {
                Text(entry.event.occurredAt, format: .dateTime.hour().minute())
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(DesignTokens.Palette.textSecondary)
                    .frame(width: 62, alignment: .trailing)
                Image(systemName: entry.event.kind.logSymbol)
                    .foregroundStyle(entry.event.kind.logColor)
                    .frame(width: 20)
                VStack(alignment: .leading, spacing: 2) {
                    Text(entry.text)
                        .foregroundStyle(DesignTokens.Palette.textPrimary)
                        .lineLimit(2)
                    if entry.showsTitle {
                        Text(entry.taskTitle)
                            .font(.caption)
                            .foregroundStyle(DesignTokens.Palette.textSecondary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 8)
                if entry.canOpen {
                    Image(systemName: "chevron.right")
                        .font(.caption2)
                        .foregroundStyle(DesignTokens.Palette.textSecondary)
                } else {
                    Text("Deleted task")
                        .font(.caption2)
                        .foregroundStyle(DesignTokens.Palette.textSecondary)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous).fill(DesignTokens.Palette.surface)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .allowsHitTesting(entry.canOpen)
        .help(entry.canOpen ? "Open “\(entry.taskTitle)”" : "This task was deleted")
        .accessibilityIdentifier("log-entry")
    }
}
#endif
