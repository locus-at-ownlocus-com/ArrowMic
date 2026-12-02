import SwiftUI

struct RecordingsView: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var renaming: Recording?
    @State private var newName = ""

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(model.recordings) { r in row(r) }
                        .onDelete { idx in idx.map { model.recordings[$0] }.forEach(model.delete) }
                } header: {
                    Text("\(model.recordings.count) recordings · WAV 44.1 kHz")
                        .textCase(nil).foregroundStyle(Theme.muted)
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .background(Theme.paper)
            .overlay {
                if model.recordings.isEmpty {
                    ContentUnavailableView("No recordings yet", systemImage: "mic", description: Text("Tap the record button to start."))
                }
            }
            .navigationTitle(Text("Recordings"))
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { Button("Done") { dismiss() } }
                ToolbarItem(placement: .topBarTrailing) { EditButton() }
            }
            .alert(Text("Rename"), isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
                TextField(text: $newName) { Text("Name") }
                Button("Save") { if let r = renaming { model.rename(r, to: newName) }; renaming = nil }
                Button("Cancel", role: .cancel) { renaming = nil }
            }
        }
        .sheet(item: $model.upgrade) { r in UpgradeView(reason: r) }
        .onDisappear { model.stopPlayback() }
    }

    private func row(_ r: Recording) -> some View {
        HStack(spacing: 12) {
            Button { model.togglePlay(r) } label: {
                Image(systemName: model.playingID == r.id ? "stop.fill" : "play.fill")
                    .font(.system(size: 15, weight: .bold))
                    .frame(width: 42, height: 42)
                    .background(Circle().fill(Theme.green))
                    .foregroundStyle(Theme.hex(0x0C1A12))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(model.playingID == r.id ? "Stop" : "Play"))
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(verbatim: r.name).font(.system(size: 15, weight: .semibold)).lineLimit(1)
                    Text("WAV").font(.system(size: 10, weight: .semibold)).foregroundStyle(Theme.accent)
                        .padding(.horizontal, 5).padding(.vertical, 1)
                        .background(RoundedRectangle(cornerRadius: 4).fill(Theme.tint))
                }
                Text(meta(r)).font(.system(size: 12)).foregroundStyle(Theme.muted).lineLimit(1)
            }
            Spacer(minLength: 0)
            ShareLink(item: model.url(for: r)) {
                Image(systemName: "square.and.arrow.up").font(.system(size: 17)).foregroundStyle(Theme.accent)
                    .frame(width: 40, height: 40)
            }
            .accessibilityLabel(Text("Share"))
        }
        .padding(.vertical, 6)
        .listRowBackground(Theme.paper)
        .contextMenu {
            Button { newName = r.name; renaming = r } label: { Label("Rename", systemImage: "pencil") }
            ShareLink(item: model.url(for: r)) { Label("Share", systemImage: "square.and.arrow.up") }
            Button(role: .destructive) { model.delete(r) } label: { Label("Delete", systemImage: "trash") }
        }
    }

    private func meta(_ r: Recording) -> String {
        let d = r.created.formatted(date: .abbreviated, time: .shortened)
        let s = Int(r.duration.rounded())
        let len = String(format: "%02d:%02d", s / 60, s % 60)
        let mode: String
        switch r.mode {
        case "solo": mode = String(localized: "One person")
        case "duo": mode = String(localized: "Two people")
        case "group": mode = String(localized: "Group")
        case "plain": mode = String(localized: "Plain recorder")
        default: mode = ""
        }
        return [d, len, mode].filter { !$0.isEmpty }.joined(separator: " · ")
    }
}
