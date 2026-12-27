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
    private let hideInset: CGFloat = 8             // 收起时藏到屏幕顶外的余量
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
    // 角落触发时面板贴哪一侧(决定展开位置与辐射动画锚点)
    private enum PanelCorner {
        case left, right
    }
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

    // ── 面板:初始不加入显示列表,屏幕外坐标只用于展开/收起动画 ──
    private func setupPanel(screen: NSScreen) {
        let sf = screen.frame
        let rect = NSRect(x: sf.midX - panelWidth / 2,
                          y: sf.maxY + hideInset,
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
        if let corner {
            panelView.clearIslandMask()
            panelWindow.hasShadow = true
            playRadiateFromCorner(corner)
        } else {
            resetRadiateState()
            animateIsland(capsule, opening: true)
        }
    }

    private func closePanel() {
        guard isOpen else { return }
        isOpen = false
        animationGeneration += 1
        let gen = animationGeneration
        currentTargetFrame = nil
        if cornerMode != nil { stopPolling() }
        guard let screen = triggerScreen else {
            panelWindow.orderOut(nil)
            return
        }
        if let corner = openedCorner {
            let cur = panelWindow.frame
            let hidden = NSRect(x: cur.minX, y: screen.frame.maxY + hideInset, width: cur.width, height: cur.height)
            // 缩回角落 + 淡出(显式动画:AppKit 的 layer-backed 视图不支持隐式动画)
            guard let layer = panelWindow.contentView?.layer else {
                panelWindow.orderOut(nil)
                panelWindow.setFrame(hidden, display: false)
                return
            }
            setRadiateAnchor(corner)
            // 从当前展示状态开始缩(展开动画中途收起也能平滑接管)
            let fromT = layer.presentation()?.transform ?? layer.transform
            let fromO = layer.presentation()?.opacity ?? layer.opacity
            let small = CATransform3DMakeScale(0.1, 0.1, 1)

            let shrink = CABasicAnimation(keyPath: "transform")
            shrink.fromValue = NSValue(caTransform3D: fromT)
            shrink.toValue = NSValue(caTransform3D: small)
            shrink.timingFunction = CAMediaTimingFunction(name: .easeIn)
            let fadeOut = CABasicAnimation(keyPath: "opacity")
            fadeOut.fromValue = fromO
            fadeOut.toValue = 0
            fadeOut.timingFunction = CAMediaTimingFunction(name: .easeIn)
            let group = CAAnimationGroup()
            group.animations = [shrink, fadeOut]
            group.duration = 0.28

            layer.removeAllAnimations()   // 打断可能未完的展开动画
            // 模型值设为终态,动画播完移除后不跳变
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.transform = small
            layer.opacity = 0
            CATransaction.commit()
            layer.add(group, forKey: "radiateOut")

            // 动画结束后真正隐藏,避免 macOS 27 把屏幕外窗口纳入空间缩略图。
            // 代次不符说明面板已重新展开,不能再隐藏;内容层到下次展开时才复位。
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.30) { [weak self] in
                guard let self = self, !self.isOpen, gen == self.animationGeneration else { return }
                self.panelWindow.orderOut(nil)
                self.panelWindow.setFrame(hidden, display: false)
            }
        } else {
            animateIsland(islandCapsules(on: screen).resting, opening: false)
        }
    }

    private func animateIsland(_ capsule: NSRect, opening: Bool) {
        let generation = animationGeneration
        let finish = { [weak self] in
            guard let self, self.animationGeneration == generation else { return }
            if !opening { self.panelWindow.orderOut(nil) }
            self.panelView.clearIslandMask()
            self.panelWindow.hasShadow = true
            if opening {
                self.panelWindow.invalidateShadow()
                if self.pendingPanelRefresh { self.renderPanel(updateFrame: true) }
                self.startPolling()
            }
        }

        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            if opening { panelWindow.orderFrontRegardless() }
            finish()
            return
        }
        panelWindow.hasShadow = false
        panelWindow.contentView?.layoutSubtreeIfNeeded()
        let compactRect = panelView.convert(panelWindow.convertFromScreen(capsule), from: nil)
        panelView.animateIslandMask(capsule: compactRect, opening: opening, completion: finish)
        if opening { panelWindow.orderFrontRegardless() }
    }

    // ── 角落辐射动画 ──
    // 窗口直接放在目标位,只对内容层做 transform(窗口 frame 不动,活跃区判断不受影响)
    private func playRadiateFromCorner(_ corner: PanelCorner) {
        guard let contentView = panelWindow.contentView, let layer = contentView.layer else {
            panelWindow.orderFrontRegardless()
            startPolling()
            return
        }
        setRadiateAnchor(corner)
        // 若是在收起动画中途重新展开,从当前展示状态接着放大,避免跳变
        let interrupted = layer.animation(forKey: "radiateOut") != nil
        let startT = interrupted
            ? (layer.presentation()?.transform ?? CATransform3DMakeScale(0.12, 0.12, 1))
            : CATransform3DMakeScale(0.12, 0.12, 1)
        let startO: Float = interrupted ? (layer.presentation()?.opacity ?? 0) : 0
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.removeAllAnimations()
        layer.transform = CATransform3DIdentity
        layer.opacity = 1
        CATransaction.commit()

        // 缩放:角落一点 → 轻微过冲 → 归位(Dynamic Island 式弹性)
        let expand = CAKeyframeAnimation(keyPath: "transform")
        expand.values = [
            NSValue(caTransform3D: startT),
            NSValue(caTransform3D: CATransform3DMakeScale(1.05, 1.05, 1)),
            NSValue(caTransform3D: CATransform3DIdentity),
        ]
        expand.keyTimes = [0, 0.7, 1]
        expand.duration = 0.44
        expand.timingFunctions = [
            CAMediaTimingFunction(name: .easeOut),
            CAMediaTimingFunction(name: .easeInEaseOut),
        ]
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = startO
        fade.toValue = 1
        fade.duration = 0.24
        fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
        let group = CAAnimationGroup()
        group.animations = [expand, fade]
        group.duration = 0.44
        layer.add(group, forKey: "radiateIn")
        panelWindow.orderFrontRegardless()   // 首帧动画准备好后再显示,避免整块面板闪现

        // 动画结束后还原锚点/启动兜底轮询;代次不符说明已被更新的展开/收起接管
        let gen = animationGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.46) { [weak self] in
            guard let self = self, self.isOpen, gen == self.animationGeneration else { return }
            self.resetRadiateState()
            self.startPolling()
        }
    }

    // 内容层锚点钉到角落(辐射源)或还原到中心;不触发隐式动画
    private func setRadiateAnchor(_ corner: PanelCorner?) {
        guard let contentView = panelWindow.contentView, let layer = contentView.layer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        switch corner {
        case .right:
            layer.anchorPoint = CGPoint(x: 1, y: 1)
            layer.position = CGPoint(x: contentView.frame.maxX, y: contentView.frame.maxY)
        case .left:
            layer.anchorPoint = CGPoint(x: 0, y: 1)
            layer.position = CGPoint(x: contentView.frame.minX, y: contentView.frame.maxY)
        case nil:
            layer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
            layer.position = CGPoint(x: contentView.frame.midX, y: contentView.frame.midY)
        }
        CATransaction.commit()
    }

    // 动画结束/被打断后,把内容层恢复为无变换、不透明、锚点居中的常态
    private func resetRadiateState() {
        guard let contentView = panelWindow.contentView, let layer = contentView.layer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.removeAllAnimations()
        layer.transform = CATransform3DIdentity
        layer.opacity = 1
        layer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
        layer.position = CGPoint(x: contentView.frame.midX, y: contentView.frame.midY)
        CATransaction.commit()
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
        if updateFrame, panelView.isAnimatingIsland {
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
        panelWindow.setFrame(newFrame, display: true, animate: true)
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
