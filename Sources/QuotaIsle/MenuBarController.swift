import AppKit
import SwiftUI

@MainActor
final class MenuBarController: NSObject {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let popover = NSPopover()
    let store = MenuQuotaStore()

    func configure(refresh: @escaping () -> Void) {
        guard let button = item.button else { return }
        button.image = NSImage(systemSymbolName: "gauge.with.dots.needle.67percent", accessibilityDescription: "QuotaIsle 额度岛")
        button.image?.isTemplate = true
        if button.image == nil { button.title = "额" }
        button.toolTip = "QuotaIsle · 全部平台额度"
        button.setAccessibilityLabel("QuotaIsle 额度岛")
        button.target = self
        button.action = #selector(toggle)
        var follow: ((PlatformRow, QuotaReading) -> Void)?
        #if QUOTA_LIVE_ACTIVITIES
        if #available(macOS 27.3, *) {
            follow = { [weak self] row, reading in
                guard let self else { return }
                NSApp.activate(ignoringOtherApps: true)
                QuotaActivityController.shared.start(row: row, reading: reading, store: self.store)
            }
            QuotaActivityController.shared.restore(store: store)
        }
        #endif
        let view = MenuDashboard(store: store, refresh: refresh, settings: { [weak self] in
            self?.popover.performClose(nil)
            SettingsWindowController.shared.show()
        }, follow: follow, stop: {
            #if QUOTA_LIVE_ACTIVITIES
            if #available(macOS 27.3, *) { QuotaActivityController.shared.stop() }
            #endif
        })
        popover.contentViewController = NSHostingController(rootView: view)
        popover.behavior = .transient
    }

    @objc private func toggle() {
        if popover.isShown { popover.performClose(nil) } else { show() }
    }

    func show() {
        guard let button = item.button else { return }
        let height = button.window?.screen?.visibleFrame.height ?? 800
        popover.contentSize = NSSize(width: 362, height: min(640, max(240, height - 60)))
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        popover.contentViewController?.view.window?.makeKey()
    }
}
