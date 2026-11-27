import AppKit
import SwiftUI

@MainActor
final class ActivityWindowController: NSWindowController {
    let store = ActivityQuotaStore()

    @available(macOS 27.3, *)
    init(refresh: @escaping () -> Void) {
        super.init(window: nil)
        let dashboard = ActivityDashboard(store: store, refresh: refresh, settings: { [weak self] in
            self?.close()
            SettingsWindowController.shared.show()
        }, follow: { [weak self] row, reading in
            guard let self else { return }
            QuotaActivityController.shared.start(row: row, reading: reading, store: self.store)
        }, stop: { QuotaActivityController.shared.stop() })
        let window = NSWindow(contentViewController: NSHostingController(rootView: dashboard))
        window.title = "额度岛"
        window.styleMask = [.titled, .closable]
        window.setContentSize(NSSize(width: 362, height: 550))
        window.center()
        window.isReleasedWhenClosed = false
        self.window = window
        QuotaActivityController.shared.restore(store: store)
    }

    required init?(coder: NSCoder) { fatalError() }

    func show() {
        showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}
