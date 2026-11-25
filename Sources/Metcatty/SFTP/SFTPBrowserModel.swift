// Metcatty — GPL-3.0-or-later.
// Dual-pane SFTP workspace (Netcatty SftpView + SftpTabBar): each side holds
// tabs, each tab is a pane on the local disk or any SSH host; transfers go
// through the shared TransferQueue.
import Foundation
import MetcattyCore
import Observation

@MainActor
@Observable
final class SFTPSideTabs {
    private(set) var panes: [FilePaneModel]
    var selectedId: UUID

    init(_ first: FilePaneModel) {
        panes = [first]
        selectedId = first.id
    }

    var current: FilePaneModel { panes.first { $0.id == selectedId } ?? panes[0] }

    func contains(_ pane: FilePaneModel) -> Bool { panes.contains { $0 === pane } }

    func append(_ pane: FilePaneModel) {
        panes.append(pane)
        selectedId = pane.id
    }

    /// Removes a tab; returns false when it was not here.
    @discardableResult
    func remove(_ pane: FilePaneModel) -> Bool {
        guard let i = panes.firstIndex(where: { $0 === pane }) else { return false }
        panes.remove(at: i)
        if selectedId == pane.id, !panes.isEmpty { selectedId = panes[min(i, panes.count - 1)].id }
        return true
    }
}

@MainActor
@Observable
final class SFTPBrowserModel {
    enum Side { case left, right }

    let host: Host
    let leftTabs: SFTPSideTabs
    let rightTabs: SFTPSideTabs
    var focusedPane: UUID
    @ObservationIgnored let connector: SSHConnector
    @ObservationIgnored let transfers: TransferQueue

    init(host: Host, connector: SSHConnector, transfers: TransferQueue) {
        self.host = host
        self.connector = connector
        self.transfers = transfers
        let l = FilePaneModel(transfers: transfers)
        let r = FilePaneModel(transfers: transfers)
        leftTabs = SFTPSideTabs(l)
        rightTabs = SFTPSideTabs(r)
        focusedPane = r.id
    }

    /// Active pane of each side.
    var left: FilePaneModel { leftTabs.current }
    var right: FilePaneModel { rightTabs.current }

    func tabs(_ side: Side) -> SFTPSideTabs { side == .left ? leftTabs : rightTabs }

    var title: String { host.displayName }

    /// Tab status mirrors the pane connected to this tab's host.
    var status: SessionStatus {
        (rightTabs.panes.first { $0.host?.id == host.id } ?? right).status
    }

    func connect() {
        left.showLocal()
        right.connect(host, connector: connector)
    }

    func disconnect() {
        for p in leftTabs.panes + rightTabs.panes { p.detach() }
    }

    func side(of pane: FilePaneModel) -> Side { leftTabs.contains(pane) ? .left : .right }

    func other(_ pane: FilePaneModel) -> FilePaneModel { side(of: pane) == .left ? right : left }

    func focus(_ pane: FilePaneModel) {
        guard focusedPane != pane.id else { return }
        focusedPane = pane.id
        other(pane).selection = []
    }

    func copyToOther(_ entries: [FileEntry], from pane: FilePaneModel) {
        guard let src = pane.backend else { return }
        other(pane).receive(entries, from: src)
    }

    // MARK: Tabs

    /// New tab on `side`: the local disk (host nil) or a host.
    func addTab(_ side: Side, host: Host?) {
        let pane = FilePaneModel(transfers: transfers)
        tabs(side).append(pane)
        if let host { pane.connect(host, connector: connector) } else { pane.showLocal() }
        focusedPane = pane.id
    }

    func select(_ pane: FilePaneModel) {
        tabs(side(of: pane)).selectedId = pane.id
        focus(pane)
    }

    /// Closing the last tab of a side resets it to a local pane.
    func closeTab(_ pane: FilePaneModel) {
        let side = side(of: pane)
        let t = tabs(side)
        pane.detach()
        guard t.remove(pane) else { return }
        if t.panes.isEmpty {
            let fresh = FilePaneModel(transfers: transfers)
            t.append(fresh)
            fresh.showLocal()
        }
        if focusedPane == pane.id { focusedPane = t.current.id }
    }
}
