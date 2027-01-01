import AppKit
import SwiftUI
import VoiceAgyCore

@MainActor
final class BannerManager: ObservableObject {
    @Published private(set) var isVisible: Bool = false
    @Published private(set) var currentPayload: BannerPayload?

    private var panel: NSPanel?
    private var hostingView: NSHostingView<AnyView>?
    private var dismissTask: Task<Void, Never>?
    private var isHovering = false
    private var remainingDuration: Double = 6.0

    private static let cardWidth: CGFloat = 376 // 360 card + 8px shadow padding on each side

    func show(
        _ payload: BannerPayload,
        position: BannerPosition,
        duration: Double,
        contentView: AnyView
    ) {
        currentPayload = payload
        remainingDuration = VoiceConfig.clampBannerDuration(duration)
        isHovering = false

        let panel = ensurePanel()
        let host: NSHostingView<AnyView>
        if let existing = hostingView {
            existing.rootView = contentView
            host = existing
        } else {
            let newHost = NSHostingView(rootView: contentView)
            newHost.translatesAutoresizingMaskIntoConstraints = true
            panel.contentView = newHost
            hostingView = newHost
            host = newHost
        }

        host.layoutSubtreeIfNeeded()
        let fitted = host.fittingSize
        let width = Self.cardWidth
        let height = max(96, min(240, ceil(fitted.height)))
        let origin = targetOrigin(width: width, height: height, position: position)
        panel.setFrame(NSRect(x: origin.x, y: origin.y, width: width, height: height), display: true)

        if !isVisible {
            panel.alphaValue = 0
            panel.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.18
                panel.animator().alphaValue = 1
            }
            isVisible = true
        } else {
            panel.alphaValue = 1
            panel.orderFrontRegardless()
        }

        startDismissTimer()
    }

    func updateContent(_ contentView: AnyView, position: BannerPosition) {
        guard isVisible, let panel, let host = hostingView else { return }
        host.rootView = contentView
        host.layoutSubtreeIfNeeded()
        let fitted = host.fittingSize
        let width = Self.cardWidth
        let height = max(96, min(240, ceil(fitted.height)))
        let origin = targetOrigin(width: width, height: height, position: position)
        panel.setFrame(NSRect(x: origin.x, y: origin.y, width: width, height: height), display: true)
    }

    func setHovering(_ hovering: Bool) {
        let wasHovering = isHovering
        isHovering = hovering
        if wasHovering && !hovering && remainingDuration < 1.8 {
            remainingDuration = 1.8
        }
    }

    func dismiss() {
        dismissTask?.cancel()
        dismissTask = nil
        isHovering = false
        guard let panel, isVisible else {
            currentPayload = nil
            isVisible = false
            return
        }
        isVisible = false
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.16
            panel.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            Task { @MainActor in
                guard let self, !self.isVisible else { return }
                panel.orderOut(nil)
                self.currentPayload = nil
            }
        })
    }

    private func startDismissTimer() {
        dismissTask?.cancel()
        dismissTask = Task { [weak self] in
            let tick: Double = 0.2
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(tick * 1_000_000_000))
                guard let self, !Task.isCancelled else { return }
                if !self.isHovering {
                    self.remainingDuration -= tick
                    if self.remainingDuration <= 0 {
                        self.dismiss()
                        return
                    }
                }
            }
        }
    }

    private func ensurePanel() -> NSPanel {
        if let panel { return panel }
        let created = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: Self.cardWidth, height: 120),
            styleMask: [.nonactivatingPanel, .borderless, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        created.level = .floating
        created.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        created.isFloatingPanel = true
        created.hidesOnDeactivate = false
        created.isOpaque = false
        created.backgroundColor = .clear
        created.hasShadow = true
        created.ignoresMouseEvents = false
        created.isMovableByWindowBackground = false
        panel = created
        return created
    }

    private func targetOrigin(width: CGFloat, height: CGFloat, position: BannerPosition) -> NSPoint {
        let mouse = NSEvent.mouseLocation
        let activeScreen = NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) })
            ?? NSScreen.main
            ?? NSScreen.screens.first
        let vf = activeScreen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let topY = vf.maxY - height - 10
        switch position {
        case .topRight:
            return NSPoint(x: vf.maxX - width - 10, y: topY)
        case .topCenter:
            return NSPoint(x: vf.midX - width / 2, y: topY)
        }
    }
}
