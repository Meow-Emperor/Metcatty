// Metcatty — GPL-3.0-or-later.
// Update window, sidebar button and settings section of the in-app updater.
import MetcattyCore
import SwiftUI

struct UpdateWindow: View {
    static let id = "update"

    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    private var updates: UpdateController { model.updates }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .frame(width: 52, height: 52)
                VStack(alignment: .leading, spacing: 4) {
                    title.font(.headline)
                    versions
                }
                Spacer(minLength: 0)
            }
            details
            HStack { buttons }
        }
        .padding(20)
        .frame(width: 480)
        .onAppear {
            // Never shown over a locked app.
            if model.isLocked { dismiss() } else { updates.windowVisible = true }
        }
        .onDisappear { updates.windowClosed() }
        .onChange(of: model.isLocked) { if model.isLocked { dismiss() } }
    }

    private var newVersion: String { updates.release?.version.description ?? "" }

    private var title: Text {
        switch updates.phase {
        case .idle: Text("Software Update")
        case .checking: Text("Checking for updates…")
        case .upToDate: Text("Metcatty is up to date")
        case .available: Text("Metcatty \(newVersion) is available")
        case .downloading: Text("Downloading Metcatty \(newVersion)…")
        case .preparing: Text("Checking the download…")
        case .ready: Text("Metcatty \(newVersion) is ready to install")
        case .restarting: Text("Restarting…")
        case .failed: Text("Update Failed")
        }
    }

    private var versions: some View {
        Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 2) {
            GridRow {
                Text("Current Version")
                CurrentVersionText(build: updates.build)
            }
            if let release = updates.release {
                GridRow {
                    Text("New Version")
                    Text(verbatim: newVersion)
                }
                if let date = release.publishedAt {
                    GridRow {
                        Text("Released")
                        Text(date, format: .dateTime.year().month().day())
                    }
                }
            }
        }
        .font(.callout)
        .foregroundStyle(.secondary)
    }

    @ViewBuilder
    private var details: some View {
        switch updates.phase {
        case .idle, .upToDate, .restarting: EmptyView()
        case .checking, .preparing: ProgressView().progressViewStyle(.linear)
        case .downloading(let fraction): ProgressView(value: fraction)
        case .available:
            notes
            if let obstacle = updates.obstacle {
                hint(Text(obstacle.explanation), symbol: "exclamationmark.triangle")
            } else {
                if !updates.build.isOfficial {
                    hint(Text("This is a local build. Updating replaces it with the official release."), symbol: "exclamationmark.triangle")
                }
                hint(Text("macOS may ask again for access to your keychain after the update. Choose Always Allow to keep using your saved passwords and keys."), symbol: "key")
            }
        case .ready:
            let activity = model.updateActivity
            VStack(alignment: .leading, spacing: 4) {
                if activity.isEmpty {
                    Text("Metcatty restarts to install the update.")
                } else {
                    Text("Metcatty restarts to install the update. This interrupts:")
                    if activity.sessions > 0 { Text("Open sessions: \(activity.sessions)") }
                    if activity.transfers > 0 { Text("Running transfers: \(activity.transfers)") }
                    if activity.portForwards > 0 { Text("Active port forwardings: \(activity.portForwards)") }
                }
            }
            if let notice = updates.restartNotice {
                Text(verbatim: notice).foregroundStyle(.red)
            }
        case .failed(let message):
            Text(verbatim: message)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var notes: some View {
        GroupBox {
            ScrollView {
                Group {
                    if let text = updates.release?.notes, !text.isEmpty {
                        MarkdownView(blocks: MarkdownBlockParser.parse(text))
                    } else {
                        Text("This release has no change notes. See the release page.").foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(4)
            }
            .frame(height: 140)
        } label: {
            Text("What's New")
        }
    }

    private func hint(_ text: Text, symbol: String) -> some View {
        Label { text.fixedSize(horizontal: false, vertical: true) } icon: { Image(systemName: symbol) }
            .font(.caption)
            .foregroundStyle(.secondary)
    }

    @ViewBuilder
    private var buttons: some View {
        switch updates.phase {
        case .idle, .upToDate:
            Spacer()
            Button("Check Now") { updates.check() }
            Button("Close") { dismiss() }.keyboardShortcut(.defaultAction)
        case .checking, .downloading, .preparing:
            Spacer()
            Button("Cancel", role: .cancel) { updates.cancel() }.keyboardShortcut(.cancelAction)
        case .available:
            Button("Release Page") { openURL(updates.pageURL) }
            Spacer()
            Button("Skip This Version") {
                updates.skip()
                dismiss()
            }
            Button("Later") { dismiss() }.keyboardShortcut(.cancelAction)
            if updates.obstacle == nil {
                Button("Update Now") { updates.downloadAndInstall() }.keyboardShortcut(.defaultAction)
            } else {
                Button("Download from Release Page") { openURL(updates.pageURL) }.keyboardShortcut(.defaultAction)
            }
        case .ready:
            Spacer()
            Button("Later") { dismiss() }.keyboardShortcut(.cancelAction)
            Button("Install and Restart") { updates.restart() }.keyboardShortcut(.defaultAction)
        case .restarting:
            Spacer()
            ProgressView().controlSize(.small)
        case .failed:
            Button("Release Page") { openURL(updates.pageURL) }
            Spacer()
            Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
            Button("Try Again") { updates.retry() }.keyboardShortcut(.defaultAction)
        }
    }
}

private struct CurrentVersionText: View {
    let build: AppBuild

    var body: some View {
        if let version = build.version?.description {
            build.isOfficial ? Text(verbatim: version) : Text("\(version) (local build)")
        } else {
            Text("Unknown")
        }
    }
}

extension UpdateInstaller.Obstacle {
    var explanation: LocalizedStringKey {
        switch self {
        case .notAnApp: "This copy is not running as an app, so it can't update itself."
        case .translocated: "macOS is running Metcatty from a temporary location. Move Metcatty to the Applications folder, open it from there and try again, or install the new version by hand."
        case .readOnlyVolume: "Metcatty is running from a disk image or another read-only volume. Drag it to the Applications folder first, or install the new version by hand."
        case .notWritable: "You don't have permission to replace Metcatty in its folder. Install the new version by hand."
        }
    }
}

/// Bottom of the sidebar; only there while an update needs attention.
struct UpdateSidebarButton: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if let label {
            Button { model.updates.showWindow() } label: {
                Label { label.lineLimit(1) } icon: { Image(systemName: "arrow.down.circle.fill") }
                    .font(.callout)
            }
            .buttonStyle(.borderless)
            .tint(.accentColor)
            .foregroundStyle(.tint)
        }
    }

    private var label: Text? {
        switch model.updates.phase {
        case .available: Text("Update Available")
        case .downloading(let fraction): Text("Downloading… \(Int(fraction * 100))%")
        case .preparing: Text("Preparing Update…")
        case .ready: Text("Restart to Update")
        case .failed: Text("Update Failed")
        case .idle, .checking, .upToDate, .restarting: nil
        }
    }
}

struct UpdateSettingsSection: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var s = model.settings
        let build = model.updates.build
        Section("Software Update") {
            LabeledContent("Current Version") { CurrentVersionText(build: build) }
            Toggle("Check for updates automatically", isOn: $s.autoCheckUpdates)
                .disabled(!build.isOfficial)
                .onChange(of: s.autoCheckUpdates) {
                    if s.autoCheckUpdates { Task { await model.updates.checkQuietly() } }
                }
            HStack {
                Group {
                    if let date = s.lastUpdateCheck {
                        Text("Last checked: \(date.formatted(date: .abbreviated, time: .shortened))")
                    } else {
                        Text("Never checked")
                    }
                }
                .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Check Now") { model.updates.check() }
                    .disabled(model.isLocked)
            }
            if !build.isOfficial {
                Text("Local builds are not checked automatically.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}
