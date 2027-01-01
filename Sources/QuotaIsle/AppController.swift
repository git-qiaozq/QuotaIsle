import AppKit

// 刘海专用窗口:不可成为 key/main
final class NotchWindow: NSWindow {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class AppController: NSObject, NSApplicationDelegate {
    #if QUOTA_LIVE_ACTIVITIES
    private var activityWindow: ActivityWindowController?
    private var pendingOpen = false
    #endif
    private var hotZone: NotchWindow!
    private var triggerScreen: NSScreen?
    private var islandMouseMonitors: [Any] = []
    private var islandDwellTimer: Timer?
    private var panelWindow: NotchWindow!
    private var panelView: PanelView!
    private var services: [QuotaService] = []
    private var lastUpdate = Date()
    private var refreshTimer: Timer?
    private var isRefreshing = false
    private var isOpen = false
    private var openedCorner: PanelCorner?   // 本次展开贴哪侧屏幕角(nil=刘海模式),决定收起动画形态
    private var animationGeneration = 0      // 展开/收起共用代次,防止旧回调隐藏重新打开的面板
    private var closeWorkItem: DispatchWorkItem?   // 延迟收起任务
    private var notchHotRect: NSRect = .zero        // 收起态刘海热区矩形
    private var currentTargetFrame: NSRect?         // 展开后面板目标矩形
    private var pollTimer: Timer?
    private var pendingPanelRefresh = false

    private let panelWidth: CGFloat = 350
    private let closeDelay: TimeInterval = 0.0     // 鼠标移出后立即收起(0延迟,下一tick执行避免过渡抖动)

    private func cameraBand(on screen: NSScreen) -> NSRect? {
        guard let left = screen.auxiliaryTopLeftArea, let right = screen.auxiliaryTopRightArea,
              !left.isEmpty, !right.isEmpty, right.minX > left.maxX else { return nil }
        return NSRect(x: left.maxX, y: left.minY, width: right.minX - left.maxX, height: left.height)
    }

    private func islandCapsules(on screen: NSScreen) -> (resting: NSRect, hovered: NSRect) {
        if let band = cameraBand(on: screen) {
            let scale = screen.backingScaleFactor
            var resting = band
            resting.size.height = (band.height * 0.8 * scale).rounded() / scale
            // 横向余量跟随系统胶囊的悬停宽度，上移距离受屏幕顶部留白限制。
            let dy = (band.height - resting.height) / 2
            let dx = dy * resting.width / resting.height
            let horizontalOutset = dx + min(2, dy)
            let lift = min(5, band.maxY - resting.maxY)
            let hovered = resting.insetBy(dx: -horizontalOutset, dy: -lift)
            return (resting, screen.backingAlignedRect(hovered, options: .alignAllEdgesOutward))
        }
        let fallback = NSRect(x: screen.frame.midX - 28, y: screen.frame.maxY - 26, width: 56, height: 20)
        return (fallback, fallback)
    }

    func applicationDidFinishLaunching(_ note: Notification) {
        NSApp.setActivationPolicy(.accessory)
        // 开机自启:按持久化意图纠正系统注册状态(用户在系统设置里改过时恢复)
        debugLog("LAUNCHATLOGIN \(LaunchAtLogin.reapplyIfNeeded())")
        #if QUOTA_LIVE_ACTIVITIES
        if #available(macOS 27.3, *) {
            activityWindow = ActivityWindowController { [weak self] in self?.refresh(force: true) }
            if pendingOpen { pendingOpen = false; activityWindow?.show() }
        }
        #endif
        triggerModeChanged()
        NotificationCenter.default.addObserver(self, selector: #selector(triggerModeChanged),
                                               name: NSApplication.didChangeScreenParametersNotification, object: nil)
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(cardVisibilityChanged),
            name: .quotaCardVisibilityDidChange,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(triggerModeChanged),
            name: .quotaTriggerModeDidChange,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(deepseekBudgetChanged),
            name: .deepseekMonthlyBudgetDidChange,
            object: nil
        )
        refresh()
        startRefreshTimer()
        setupActivityGates()
    }

    #if QUOTA_LIVE_ACTIVITIES
    func application(_ application: NSApplication, open urls: [URL]) {
        guard #available(macOS 27.3, *) else { return }
        guard urls.contains(where: { $0.scheme == "quotaisle" && $0.host == "quotas" }) else { return }
        if let activityWindow { activityWindow.show() } else { pendingOpen = true }
    }
    #endif

    private func startRefreshTimer() {
        refreshTimer?.invalidate()
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) {
            [weak self] _ in Task { @MainActor in self?.refresh(force: false) }
        }
    }

    private func stopRefreshTimer() {
        refreshTimer?.invalidate()
        refreshTimer = nil
    }

    // ── 层2: 活跃度门控 ──
    // 睡眠/锁屏/显示器睡眠时暂停后台定时器(四家全部不发请求,省电+省风险)
    // 唤醒/解锁时恢复,并立即刷一次
    private var isPaused = false
    private func setupActivityGates() {
        let ws = NSWorkspace.shared.notificationCenter
        ws.addObserver(self, selector: #selector(systemSleeping),
                       name: NSWorkspace.willSleepNotification, object: nil)
        ws.addObserver(self, selector: #selector(systemWoke),
                       name: NSWorkspace.didWakeNotification, object: nil)
        // 屏幕睡眠(锁屏/显示器关)用分布式通知
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(screenSlept),
            name: NSNotification.Name("com.apple.screenIsLocked"), object: nil)
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(screenWoke),
            name: NSNotification.Name("com.apple.screenIsUnlocked"), object: nil)
    }
    @objc private func systemSleeping() { pauseForSleep() }
    @objc private func systemWoke() { resumeFromSleep() }
    @objc private func screenSlept() { pauseForSleep() }
    @objc private func screenWoke() { resumeFromSleep() }

    private func pauseForSleep() {
        guard !isPaused else { return }
        isPaused = true
        cancelIslandDwell()
        stopPolling()
        stopRefreshTimer()
    }
    private func resumeFromSleep() {
        guard isPaused else { return }
        isPaused = false
        if cornerMode == nil || isOpen { startPolling() }
        if cornerMode == nil { updateIslandDwell(at: NSEvent.mouseLocation) }
        startRefreshTimer()
        refresh(force: true)   // 唤醒后立即取一次实时数据
    }

    // ── 再次点击 app 图标(运行中) → 弹出设置窗口 ──
    func applicationShouldHandleReopen(_ sender: NSApplication,
                                       hasVisibleWindows flag: Bool) -> Bool {
        SettingsWindowController.shared.show()
        return true
    }

    // ── 关掉设置窗口不要退出 app(刘海功能继续可用) ──
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        return false
    }

    #if QUOTA_LIVE_ACTIVITIES
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if #available(macOS 27.3, *), activityWindow?.store.activityID != nil {
            Task { @MainActor in
                await QuotaActivityController.shared.finishForQuit()
                sender.reply(toApplicationShouldTerminate: true)
            }
            return .terminateLater
        }
        return .terminateNow
    }
    #endif

    // ── app 退出时移除观察者 ──
    func applicationWillTerminate(_ notification: Notification) {
        stopWatchingIsland()
        stopPolling()
        NotificationCenter.default.removeObserver(self)
    }

    // ── 热区矩形:按触发方式计算 ──
    // 灵动岛模式使用屏幕上方两侧可用区域之间的空隙。
    // 角落模式:贴死屏幕左上/右上角的一小块,光标甩进角落即触发(类触发角)
    // 角落触发时面板贴哪一侧(决定展开位置与展开锚点)
    private var cornerMode: PanelCorner? {
        switch QuotaDisplayPreferences.triggerMode {
        case .notch: return nil
        case .topLeftCorner: return .left
        case .topRightCorner: return .right
        }
    }

    private func hotZoneRect(for screen: NSScreen) -> NSRect {
        let sf = screen.frame
        switch QuotaDisplayPreferences.triggerMode {
        case .notch:
            return cameraBand(on: screen) ?? NSRect(x: sf.midX - 100, y: sf.maxY - 10, width: 200, height: 10)
        case .topLeftCorner:
            let s: CGFloat = 16
            return NSRect(x: sf.minX, y: sf.maxY - s, width: s, height: s)
        case .topRightCorner:
            let s: CGFloat = 16
            return NSRect(x: sf.maxX - s, y: sf.maxY - s, width: s, height: s)
        }
    }

    private func setupHotZone(screen: NSScreen) {
        let rect = hotZoneRect(for: screen)
        notchHotRect = rect
        if cornerMode == nil {
            startWatchingIsland()
            return
        }
        hotZone = NotchWindow(contentRect: rect, styleMask: .borderless,
                              backing: .buffered, defer: false)
        hotZone.level = .statusBar
        hotZone.backgroundColor = .clear
        hotZone.isOpaque = false
        hotZone.hasShadow = false
        hotZone.ignoresMouseEvents = false
        // transient 在调度中心隐藏;stationary 会保留窗口参与显示。
        hotZone.collectionBehavior = [.canJoinAllSpaces, .transient, .fullScreenAuxiliary, .ignoresCycle]

        let hv = HoverView(frame: hotZone.contentView!.bounds)
        hv.autoresizingMask = [.width, .height]
        hv.onEnter = { [weak self] in self?.openPanel() }
        hv.onExit  = { [weak self] in self?.requestClose() }
        hotZone.contentView = hv
        hotZone.orderFrontRegardless()
    }

    // 系统岛保持可点击。鼠标事件能捕获短暂的进出，轮询补上系统窗口未派发的移动。
    private func startWatchingIsland() {
        let events: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDown, .rightMouseDown, .otherMouseDown]
        let observe: (NSEvent) -> Void = { [weak self] event in
            if event.type == .mouseMoved {
                let point = event.window?.convertPoint(toScreen: event.locationInWindow) ?? event.locationInWindow
                self?.updateIslandDwell(at: point)
            } else {
                self?.cancelIslandDwell()
            }
        }
        let global = NSEvent.addGlobalMonitorForEvents(matching: events, handler: observe)
        let local = NSEvent.addLocalMonitorForEvents(matching: events) { event in
            observe(event)
            return event
        }
        islandMouseMonitors = [global, local].compactMap { $0 }
        startPolling()
        updateIslandDwell(at: NSEvent.mouseLocation)
    }

    private func updateIslandDwell(at point: NSPoint) {
        guard !isOpen, !isPaused, NSMouseInRect(point, notchHotRect, false), NSEvent.pressedMouseButtons == 0 else {
            cancelIslandDwell()
            return
        }
        guard islandDwellTimer == nil else { return }
        let timer = Timer(timeInterval: QuotaTriggerMode.islandDwellDuration, target: self,
                          selector: #selector(islandDwellFinished), userInfo: nil, repeats: false)
        islandDwellTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    @objc private func islandDwellFinished() {
        islandDwellTimer = nil
        guard !isPaused, cornerMode == nil, NSEvent.pressedMouseButtons == 0,
              NSMouseInRect(NSEvent.mouseLocation, notchHotRect, false) else { return }
        openPanel()
    }

    private func cancelIslandDwell() {
        islandDwellTimer?.invalidate()
        islandDwellTimer = nil
    }

    private func stopWatchingIsland() {
        cancelIslandDwell()
        islandMouseMonitors.forEach { NSEvent.removeMonitor($0) }
        islandMouseMonitors.removeAll()
    }

    // ── 面板:初始不加入显示列表,展开前定位到最终位置 ──
    private func setupPanel(screen: NSScreen) {
        let sf = screen.frame
        let rect = NSRect(x: sf.midX - panelWidth / 2,
                          y: sf.maxY,
                          width: panelWidth, height: 400)
        panelWindow = NotchWindow(contentRect: rect, styleMask: .borderless,
                                  backing: .buffered, defer: false)
        panelWindow.level = .statusBar
        panelWindow.backgroundColor = .clear
        panelWindow.isOpaque = false
        panelWindow.hasShadow = true
        panelWindow.isMovable = false
        panelWindow.collectionBehavior = [.canJoinAllSpaces, .transient, .fullScreenAuxiliary, .ignoresCycle]
        panelWindow.animationBehavior = .none   // 显隐由自定义动画负责,orderOut 不再追加系统动画

        panelView = PanelView(onClickURL: { [weak self] url in self?.openURL(url) })
        #if QUOTA_LIVE_ACTIVITIES
        if let activityWindow { panelView.openActivityDetails = { [weak activityWindow] in activityWindow?.show() } }
        #endif
        let container = HoverView(frame: NSRect(x: 0, y: 0, width: panelWidth, height: 400))
        // 容器透明,完全由 PanelView 负责形状和颜色(避免容器白底露出边框线)
        container.wantsLayer = true
        container.layer?.backgroundColor = .clear
        container.onEnter = { [weak self] in self?.cancelClose() }     // 进面板 → 保持
        container.onExit  = { [weak self] in self?.requestClose() }    // 离面板 → 查活跃区后决定
        panelView.frame = container.bounds
        panelView.autoresizingMask = [.width, .height]
        container.addSubview(panelView)
        panelWindow.contentView = container
        panelWindow.alphaValue = 1
        debugLog("SETUP screen=\(sf) visibleFrame=\(screen.visibleFrame) panelW=\(panelWidth)")
    }

    private func openPanel() {
        cancelClose()
        guard !isOpen, let screen = triggerScreen else { return }
        isOpen = true
        animationGeneration += 1
        let sf = screen.frame
        let island = islandCapsules(on: screen)
        let capsule = island.hovered
        let corner = cornerMode
        openedCorner = corner
        panelView.notchInset = corner == nil ? island.resting.height : 0
        renderPanel()
        let targetX: CGFloat
        switch corner {
        case .right: targetX = sf.maxX - panelWidth + 1
        case .left:  targetX = sf.minX - 1
        case nil:    targetX = capsule.midX - panelWidth / 2
        }
        // fittingSize 已含 notchInset → 总高度 = 刘海融合区 + 内容
        let totalH = panelView.fittingSize.height
        let top = corner == nil ? capsule.maxY : sf.maxY + 2
        let target = NSRect(x: targetX, y: top - totalH, width: panelWidth, height: totalH)
        currentTargetFrame = target
        debugLog("OPEN target=\(target) capsule=\(capsule)")
        panelWindow.setFrame(target, display: false)
        transitionPanel(capsule: capsule, opening: true)
    }

    private func closePanel() {
        guard isOpen else { return }
        isOpen = false
        animationGeneration += 1
        currentTargetFrame = nil
        if cornerMode != nil { stopPolling() }
        guard let screen = triggerScreen else {
            panelWindow.orderOut(nil)
            panelView.clearTransition()
            return
        }
        transitionPanel(capsule: islandCapsules(on: screen).resting, opening: false)
    }

    // 窗口保持最终尺寸。只裁剪内容，鼠标热区和文字排版不随动画改变。
    private func transitionPanel(capsule: NSRect, opening: Bool) {
        let generation = animationGeneration
        panelWindow.hasShadow = false
        panelWindow.contentView?.layoutSubtreeIfNeeded()
        let compact = panelView.convert(panelWindow.convertFromScreen(capsule), from: nil)
        panelView.transition(corner: openedCorner, capsule: compact, opening: opening,
                             reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion) { [weak self] in
            guard let self, self.animationGeneration == generation else { return }
            if !opening { self.panelWindow.orderOut(nil) }
            self.panelView.clearTransition()
            self.panelWindow.hasShadow = true
            if opening {
                self.panelWindow.invalidateShadow()
                if self.pendingPanelRefresh { self.renderPanel(updateFrame: true) }
                self.startPolling()
            }
        }
        if opening { panelWindow.orderFrontRegardless() }
    }

    // ── 光标是否还在「刘海热区 ∪ 面板」连续活跃区内 ──
    private func isCursorInActiveArea() -> Bool {
        let p = NSEvent.mouseLocation
        if notchHotRect.insetBy(dx: -3, dy: -3).contains(p) { return true }
        return currentTargetFrame?.insetBy(dx: -3, dy: -3).contains(p) ?? false
    }

    // ── 鼠标可能离开 → 查光标实际位置决定收不收 ──
    private func requestClose() {
        if isCursorInActiveArea() { return }      // 还在活跃区 → 保持打开
        // 真正离开了 → 下一 tick 收起(避免同一帧抖动)
        closeWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in self?.closePanel() }
        closeWorkItem = item
        DispatchQueue.main.async(execute: item)
    }

    private func startPolling() {
        guard pollTimer == nil, !isPaused else { return }
        let timer = Timer(timeInterval: 0.15, target: self,
                          selector: #selector(checkPointer), userInfo: nil, repeats: true)
        timer.tolerance = 0.025
        pollTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    @objc private func checkPointer() {
        if isOpen {
            if !isCursorInActiveArea() { closePanel() }
        } else {
            updateIslandDwell(at: NSEvent.mouseLocation)
        }
    }
    private func stopPolling() {
        pollTimer?.invalidate(); pollTimer = nil
    }

    private func cancelClose() {
        closeWorkItem?.cancel(); closeWorkItem = nil
    }

    private func refresh(force: Bool = false) {
        guard !isRefreshing, !isPaused else { return }
        isRefreshing = true
        #if QUOTA_LIVE_ACTIVITIES
        activityWindow?.store.refreshing = true
        #endif
        QuotaFetcher.fetch(force: force) { [weak self] svcs in
            guard let self = self else { return }
            self.isRefreshing = false
            #if QUOTA_LIVE_ACTIVITIES
            if #available(macOS 27.3, *), let store = self.activityWindow?.store {
                store.apply(svcs)
                QuotaActivityController.shared.update(from: store)
            }
            #endif
            self.services = svcs
            self.lastUpdate = Date()
            if self.isOpen { self.renderPanel(updateFrame: true) }
        }
    }

    @objc private func cardVisibilityChanged() {
        #if QUOTA_LIVE_ACTIVITIES
        activityWindow?.store.reorder()
        #endif
        guard isOpen else { return }
        renderPanel(updateFrame: true)
    }

    @objc private func deepseekBudgetChanged() {
        #if QUOTA_LIVE_ACTIVITIES
        if #available(macOS 27.3, *), let store = activityWindow?.store {
            store.objectWillChange.send()
            QuotaActivityController.shared.update(from: store)
        }
        #endif
        guard isOpen else { return }
        renderPanel(updateFrame: true)
    }

    // ── 触发方式切换:收起面板,把热区搬到新位置 ──
    @objc private func triggerModeChanged() {
        stopWatchingIsland()
        stopPolling()
        if isOpen { closePanel() }
        hotZone?.orderOut(nil)
        hotZone = nil
        if cornerMode == nil {
            triggerScreen = NSScreen.screens.first { cameraBand(on: $0) != nil } ?? NSScreen.main
        } else {
            triggerScreen = NSScreen.main
        }
        guard let screen = triggerScreen else { return }
        if panelWindow == nil { setupPanel(screen: screen) }
        setupHotZone(screen: screen)
    }

    private func renderPanel(updateFrame: Bool = false) {
        if updateFrame, panelView.isTransitioning {
            pendingPanelRefresh = true
            return
        }
        pendingPanelRefresh = false
        let visible = QuotaDisplayPreferences.visibleServices(from: services)
        let emptyMessage = services.isEmpty
            ? "无法读取数据（probe 脚本未返回）"
            : "没有可显示的卡片"
        panelView.render(visible, updated: lastUpdate, emptyMessage: emptyMessage)

        guard updateFrame, isOpen, let target = currentTargetFrame else { return }
        let newHeight = panelView.fittingSize.height
        guard newHeight != target.height else { return }
        let newFrame = NSRect(x: target.origin.x,
                              y: target.maxY - newHeight,
                              width: target.width,
                              height: newHeight)
        currentTargetFrame = newFrame
        panelWindow.setFrame(newFrame, display: true, animate: !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
    }

    private func openURL(_ s: String) {
        if let u = URL(string: s) { NSWorkspace.shared.open(u) }
    }

    // ── 诊断:把几何坐标写到文件,便于排查贴合问题 ──
    private func debugLog(_ s: String) {
        #if DEBUG
        NSLog("QuotaIsle: %@", s)
        #endif
    }
}

// 用 tracking area 检测鼠标进/出
final class HoverView: NSView {
    var onEnter: (() -> Void)?
    var onExit: (() -> Void)?
    private var ta: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let ta = ta { removeTrackingArea(ta) }
        let area = NSTrackingArea(rect: bounds,
                                  options: [.mouseEnteredAndExited, .activeAlways,
                                            .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area); ta = area
    }
    override func mouseEntered(with event: NSEvent) { onEnter?() }
    override func mouseExited(with event: NSEvent) { onExit?() }
}
