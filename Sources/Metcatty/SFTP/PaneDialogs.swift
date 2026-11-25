// Metcatty — GPL-3.0-or-later.
// Small pane dialogs (Netcatty SftpMoveToDialog / SftpCreateArchiveDialog).
import SwiftUI

struct MoveToDialog: View {
    @Environment(\.dismiss) private var dismiss
    let items: [FileEntry]
    @Binding var path: String
    let apply: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Move To").font(.headline)
                Text(summary).foregroundStyle(.secondary).lineLimit(2)
            }
            TextField("Destination folder", text: $path)
                .textFieldStyle(.roundedBorder)
                .font(.callout.monospaced())
                .onSubmit(submit)
            Text("Absolute path, or relative to the current folder.")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Move", action: submit)
                    .keyboardShortcut(.defaultAction)
                    .disabled(path.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 420)
    }

    private var summary: String {
        items.count == 1 ? items[0].name : String(localized: "\(items.count) items")
    }

    private func submit() {
        guard !path.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        apply()
        dismiss()
    }
}

struct CompressDialog: View {
    @Environment(\.dismiss) private var dismiss
    let items: [FileEntry]
    @Binding var name: String
    let apply: (ArchiveFormat) -> Void
    @ViewState private var format: ArchiveFormat = .tarGz

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Compress").font(.headline)
                Text(items.count == 1 ? items[0].name : String(localized: "\(items.count) items"))
                    .foregroundStyle(.secondary).lineLimit(2)
            }
            HStack(spacing: 6) {
                TextField("Archive name", text: $name)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(submit)
                Picker("Format", selection: $format) {
                    ForEach(ArchiveFormat.allCases) { f in Text(verbatim: f.rawValue).tag(f) }
                }
                .labelsHidden()
                .fixedSize()
            }
            Text("The archive is created in the current folder on the server.")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Compress", action: submit)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!valid)
            }
        }
        .padding(20)
        .frame(width: 420)
    }

    private var valid: Bool {
        let n = name.trimmingCharacters(in: .whitespaces)
        return !n.isEmpty && !n.contains("/")
    }

    private func submit() {
        guard valid else { return }
        apply(format)
        dismiss()
    }
}
