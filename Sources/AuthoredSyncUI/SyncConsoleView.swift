import SwiftUI
import AuthoredSync

/// A one-screen console: what this phone holds, what the server holds, the outbox, refused agent
/// writes, and the author-tagged history, with buttons for each scenario.
public struct SyncConsoleView: View {
    @Bindable private var model: SyncConsoleModel

    public init(model: SyncConsoleModel) { self.model = model }

    public var body: some View {
        NavigationStack {
            List {
                statusSection
                if let conflicts = model.state?.conflicts, !conflicts.isEmpty {
                    Section("Agent writes the server refused") {
                        ForEach(conflicts.reversed()) { conflict in
                            VStack(alignment: .leading, spacing: 2) {
                                Text("\(conflict.entity.rawValue).\(conflict.field)").font(.caption.monospaced())
                                Text("Agent wanted “\(conflict.agentValue ?? "—")”").font(.subheadline)
                                Text("Kept the person's “\(conflict.keptValue ?? "—")”")
                                    .font(.subheadline.weight(.semibold)).foregroundStyle(.green)
                            }
                        }
                    }
                }
                Section("Tasks on this phone · server") {
                    ForEach(model.entityIDs, id: \.self) { entity in
                        taskRow(entity)
                    }
                }
                Section("History (author-tagged, newest first)") {
                    ForEach((model.state?.history ?? []).reversed().prefix(6)) { entry in
                        historyRow(entry)
                    }
                }
                Section("Outbox (\(model.state?.outbox.count ?? 0))") {
                    let outbox = model.state?.outbox ?? []
                    if outbox.isEmpty {
                        Text("Empty: every write is confirmed").foregroundStyle(.secondary)
                    }
                    ForEach(outbox) { mutation in
                        HStack {
                            Text("\(mutation.key.description)").font(.caption.monospaced())
                            Text("\(mutation.entity.rawValue).\(mutation.field)").font(.caption)
                            Spacer()
                            Text(mutation.state == .parked ? "PARKED" : "try \(mutation.attempts)")
                                .font(.caption2.bold())
                                .foregroundStyle(mutation.state == .parked ? .red : .secondary)
                        }
                    }
                }
                Section("Activity") {
                    ForEach(Array(model.events.enumerated()), id: \.offset) { _, line in
                        Text(line).font(.caption)
                    }
                }
            }
            .navigationTitle("Two writers, one store")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .safeAreaInset(edge: .bottom) { actions }
        }
    }

    private var statusSection: some View {
        Section {
            HStack {
                Label(model.networkDown ? "Pushes failing" : "Online",
                      systemImage: model.networkDown ? "wifi.slash" : "wifi")
                    .foregroundStyle(model.networkDown ? .red : .green)
                Spacer()
                if let failures = model.state?.consecutiveFailures, failures > 0 {
                    Text("\(failures) failed in a row").font(.caption).foregroundStyle(.red)
                }
                if model.isBusy { ProgressView() }
            }
        }
    }

    private func taskRow(_ entity: EntityID) -> some View {
        let local = model.state?.values[entity] ?? [:]
        let remote = model.serverValues[entity] ?? [:]
        return VStack(alignment: .leading, spacing: 3) {
            Text(local["title"] ?? "—").font(.headline)
            Text("status \(local["status"] ?? "—") · owner \(local["owner"] ?? "—")")
                .font(.caption).foregroundStyle(.secondary)
            if remote != local {
                Text("server: \(remote["title"] ?? "—") · \(remote["status"] ?? "—")")
                    .font(.caption2).foregroundStyle(.orange)
            }
        }
    }

    private func historyRow(_ entry: HistoryEntry) -> some View {
        HStack(alignment: .top) {
            Text(authorLabel(entry)).font(.caption2.bold())
                .padding(.horizontal, 6).padding(.vertical, 2)
                .background(authorColor(entry).opacity(0.18), in: Capsule())
            VStack(alignment: .leading) {
                ForEach(entry.changes, id: \.field) { change in
                    Text("\(entry.entity.rawValue).\(change.field) → \(change.newValue ?? "—")")
                        .font(.caption)
                }
            }
            Spacer()
            Text(statusLabel(entry)).font(.caption2).foregroundStyle(.secondary)
        }
    }

    private var actions: some View {
        let first = model.entityIDs.first ?? EntityID("task")
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack {
                Button("Sync") { Task { await model.syncNow() } }
                Button("Agent edit") {
                    Task { await model.agentEdit(first, field: "status", value: "in progress") }
                }
                Button("Race on web") {
                    Task { await model.raceOnWeb(first, humanTitle: "Edited on the web", agentTitle: "Agent's title") }
                }
                Button("Race on phone") {
                    Task { await model.raceOnDevice(first, humanTitle: "Edited on this phone", agentTitle: "Agent's title") }
                }
                Button(model.networkDown ? "Network on" : "Network off") {
                    Task { await model.setNetworkDown(!model.networkDown) }
                }
                Button("Retry parked") { Task { await model.retryParked() } }
                Button("Undo agent") { Task { await model.undoLatestAgentChange() } }
            }
            .buttonStyle(.bordered)
            .padding(.horizontal)
            .padding(.vertical, 8)
        }
        .background(.bar)
        .disabled(model.isBusy)
    }

    private func authorLabel(_ entry: HistoryEntry) -> String {
        switch (entry.author, entry.origin) {
        case (.user, .thisDevice): entry.undoes == nil ? "You" : "You (undo)"
        case (.user, .server): "Person (web)"
        case (.agent(let id), _): "Agent \(id.rawValue)"
        }
    }

    private func authorColor(_ entry: HistoryEntry) -> Color {
        if case .agent = entry.author { return .purple }
        return entry.origin == .thisDevice ? .blue : .teal
    }

    private func statusLabel(_ entry: HistoryEntry) -> String {
        switch entry.status {
        case .awaitingServer: "waiting"
        case .confirmed: entry.undoneBy == nil ? "confirmed" : "undone"
        case .rejected: "refused"
        case .received: "received"
        }
    }
}
