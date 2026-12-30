// Metcatty — GPL-3.0-or-later.
// Layout helpers for small windows and screens.
import AppKit
import MetcattyCore
import SwiftUI

/// Two resizable parts: side by side when both fit, otherwise stacked.
/// Unlike `HSplitView`, it never asks for more room than it is given, so it
/// can't push the sidebar or the AI panel out of the window. Both parts keep
/// their identity when the direction changes (a terminal is not re-created and
/// doesn't take the keyboard focus).
struct AdaptiveSplit<First: View, Second: View>: View {
    var minFirst: CGFloat = 300
    var minSecond: CGFloat = 300
    /// Initial width of the second part (nil = half).
    var idealSecond: CGFloat?
    var showsSecond = true
    @ViewBuilder var first: First
    @ViewBuilder var second: Second

    /// Divider positions chosen by the user, per direction.
    @ViewState private var sideFraction: Double?
    @ViewState private var stackFraction: Double?
    private let handle: CGFloat = 5
    private let minStackedFirst: CGFloat = 100
    private let minStackedSecond: CGFloat = 150

    var body: some View {
        GeometryReader { geo in
            let stacked = showsSecond && SplitMetrics.isStacked(width: geo.size.width - handle, minFirst: minFirst, minSecond: minSecond)
            let space = (stacked ? geo.size.height : geo.size.width) - handle
            let length = SplitMetrics.firstLength(
                available: space, fraction: stacked ? stackFraction : sideFraction, idealSecond: stacked ? nil : idealSecond.map(Double.init),
                minFirst: stacked ? minStackedFirst : minFirst, minSecond: stacked ? minStackedSecond : minSecond)
            let layout = stacked ? AnyLayout(VStackLayout(spacing: 0)) : AnyLayout(HStackLayout(spacing: 0))
            layout {
                part(first, length: showsSecond ? length : nil, stacked: stacked, in: geo.size)
                if showsSecond {
                    divider(stacked: stacked, space: space)
                    part(second, length: max(0, space - length), stacked: stacked, in: geo.size)
                }
            }
            .coordinateSpace(.named("split"))
        }
    }

    private func part(_ view: some View, length: CGFloat?, stacked: Bool, in size: CGSize) -> some View {
        view
            .frame(width: stacked ? size.width : length ?? size.width, height: stacked ? length ?? size.height : size.height)
            .clipped()
    }

    private func divider(stacked: Bool, space: CGFloat) -> some View {
        SplitDivider(stacked: stacked, thickness: handle, fill: Color(nsColor: .windowBackgroundColor), space: "split") { position in
            guard space > 0 else { return }
            let fraction = Double(position / space)
            if stacked { stackFraction = fraction } else { sideFraction = fraction }
        }
    }
}

/// Draggable line between two parts of a split. Reports where its leading (or
/// top) edge should go, in the coordinate space named `space`.
struct SplitDivider: View {
    let stacked: Bool
    let thickness: CGFloat
    let fill: Color
    let space: String
    let onDrag: (CGFloat) -> Void

    var body: some View {
        Rectangle()
            .fill(fill)
            .overlay {
                Rectangle().fill(Color(nsColor: .separatorColor))
                    .frame(width: stacked ? nil : 1, height: stacked ? 1 : nil)
            }
            .frame(width: stacked ? nil : thickness, height: stacked ? thickness : nil)
            .contentShape(Rectangle())
            .pointerStyle(stacked ? .rowResize : .columnResize)
            .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .named(space)).onChanged { drag in
                onDrag((stacked ? drag.location.y : drag.location.x) - thickness / 2)
            })
    }
}

extension View {
    /// Fixed size for sheets and the settings window, lowered on small screens
    /// (the content scrolls) so the buttons stay reachable.
    func screenFittingFrame(width: CGFloat, height: CGFloat) -> some View {
        let screen = NSScreen.main?.visibleFrame.height ?? height + 100
        return frame(width: width, height: min(height, max(320, screen - 100)))
    }
}

extension NSWindow {
    /// Brings a window that is larger than its screen back inside it, e.g.
    /// after an external display was unplugged.
    func fitToScreen() {
        guard !styleMask.contains(.fullScreen), let area = (screen ?? .main)?.visibleFrame,
              frame.width > area.width || frame.height > area.height else { return }
        var f = frame
        f.size.width = min(f.width, area.width)
        f.size.height = min(f.height, area.height)
        f.origin.x = min(max(f.minX, area.minX), area.maxX - f.width)
        f.origin.y = min(max(f.minY, area.minY), area.maxY - f.height)
        setFrame(f, display: true)
    }
}
