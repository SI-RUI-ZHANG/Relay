import AppKit
import SwiftUI

@MainActor final class MenuWindow: NSPanel {
    var onClose: (() -> Void)?
    private var targetHeight: CGFloat = 0
    private var anchor: NSPoint?
    private var transition = 0
    var isOpen: Bool { anchor != nil }
    private var reduced: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    init(_ content: some View) {
        // A hidden title bar brings the system's own corners, outline and shadow.
        super.init(
            contentRect: .zero, styleMask: [.titled, .fullSizeContentView, .nonactivatingPanel], backing: .buffered,
            defer: false)
        title = "Relay"
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        isMovable = false
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        allowsToolTipsWhenApplicationIsInactive = true
        // Taking the focus back from a confirmation on mouse-down would cancel the drag it begins.
        becomesKeyOnlyIfNeeded = true
        animationBehavior = .none
        level = .statusBar
        collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .ignoresCycle]

        let background = NSVisualEffectView()
        background.material = .popover
        background.state = .active
        let scene = content.onGeometryChange(for: CGFloat.self) {
            $0.size.height
        } action: { [weak self] height in
            guard let self, height > 0, ceil(height) != targetHeight else { return }
            targetHeight = ceil(height)
            if let anchor { move(to: anchor, duration: PanelMotion.resize) }
        }
        .frame(minHeight: 0, maxHeight: .infinity, alignment: .top)
        let host = NSHostingView(rootView: scene)
        let initial = host.fittingSize
        host.sizingOptions = []
        host.safeAreaRegions = []
        host.translatesAutoresizingMaskIntoConstraints = false
        background.addSubview(host)
        // The host measures its natural height independently of the animating bottom edge.
        NSLayoutConstraint.activate([
            host.topAnchor.constraint(equalTo: background.topAnchor),
            host.bottomAnchor.constraint(equalTo: background.bottomAnchor),
            host.leadingAnchor.constraint(equalTo: background.leadingAnchor),
            host.trailingAnchor.constraint(equalTo: background.trailingAnchor),
        ])
        contentView = background
        setContentSize(initial)
    }

    private func move(to point: NSPoint, duration: TimeInterval, opacity: CGFloat? = nil) {
        let height = isOpen && targetHeight > 0 ? targetHeight : frame.height
        let target = NSRect(x: point.x, y: point.y - height, width: frame.width, height: height)
        let ticket = transition
        NSAnimationContext.runAnimationGroup { context in
            context.duration = reduced ? 0 : duration
            context.timingFunction = CAMediaTimingFunction(name: isOpen ? .easeOut : .easeIn)
            if let opacity { animator().alphaValue = opacity }
            animator().setFrame(target, display: true)
        } completionHandler: { [weak self] in
            guard opacity == 0 else { return }
            Task { @MainActor in
                guard let self, ticket == self.transition, !self.isOpen else { return }
                self.orderOut(nil)
            }
        }
    }

    func open(under icon: NSRect) {
        guard !isOpen else { return }
        layoutIfNeeded()
        let point = Self.corner(width: frame.width, under: icon, on: NSScreen.screens.map(\.frame))
        transition += 1
        anchor = point
        if !isVisible {
            if targetHeight > 0 { setContentSize(NSSize(width: frame.width, height: targetHeight)) }
            setFrameTopLeftPoint(NSPoint(x: point.x, y: point.y + (reduced ? 0 : 4)))
            alphaValue = reduced ? 1 : 0.08
        }
        ignoresMouseEvents = false
        makeKeyAndOrderFront(nil)
        move(to: point, duration: 0.14, opacity: 1)
    }

    /// The top left corner, centered below the icon and inside its screen. While the menu bar is
    /// hidden the icon sits just above the screen, so look below it and allow for the bar.
    nonisolated static func corner(width: CGFloat, under icon: NSRect, on screens: [NSRect]) -> NSPoint {
        let below = NSPoint(x: icon.midX, y: icon.minY - 1)
        let screen = screens.first { $0.contains(below) } ?? screens.first ?? .zero
        return NSPoint(
            x: max(screen.minX + 8, min(icon.midX - width / 2, screen.maxX - width - 8)),
            y: min(icon.minY, screen.maxY - icon.height) - 6)
    }

    override func constrainFrameRect(_ frame: NSRect, to screen: NSScreen?) -> NSRect { frame }
    /// Escape dismisses a confirmation first. The panel keeps the focus while one is open.
    override func cancelOperation(_ sender: Any?) {
        if let popover = childWindows?.last(where: \.isVisible) { popover.cancelOperation(sender) } else { close() }
    }
    override func close() {
        guard let point = anchor else { return }
        transition += 1
        anchor = nil
        ignoresMouseEvents = true
        onClose?()
        move(to: NSPoint(x: point.x, y: point.y + (reduced ? 0 : 4)), duration: 0.09, opacity: 0)
    }
}
