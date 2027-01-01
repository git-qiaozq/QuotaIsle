import AppKit

// 用实际窗口的 presentation layer 检查动画，不启动采集器或修改用户偏好。
@main @MainActor
enum PanelMotionTests {
    static func main() {
        NSApplication.shared.setActivationPolicy(.accessory)
        let preview = CommandLine.arguments.contains("--preview")
        guard let screen = NSScreen.main?.frame else {
            fatalError("请在有显示器的 macOS 图形会话中运行测试")
        }
        let window = NSPanel(contentRect: NSRect(x: screen.midX, y: screen.maxY + 900, width: 350, height: 400),
                             styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        if preview { window.level = .statusBar }
        window.backgroundColor = .clear
        window.isOpaque = false
        window.ignoresMouseEvents = true
        window.animationBehavior = .none
        window.hasShadow = false
        let host = NSView(frame: window.contentView!.bounds)
        host.wantsLayer = true
        window.contentView = host
        let panel = PanelView(onClickURL: { _ in })
        panel.frame = host.bounds
        panel.autoresizingMask = [.width, .height]
        host.addSubview(panel)

        func service(_ name: String, _ pct: Double, _ weekly: Double) -> QuotaService {
            QuotaService(id: name.lowercased(), name: name, plan: "Pro", status: "ok", detail: "", metrics: [
                QuotaMetric(label: "5 小时", usedPct: pct, resetAt: nil, reset: "2小时", text: nil),
                QuotaMetric(label: "周窗口", usedPct: weekly, resetAt: nil, reset: "4天", text: nil)
            ], url: "", sampledAt: nil, balance: nil)
        }
        let data = [service("Codex", 37, 62), service("Claude", 74, 29), service("Kimi", 51, 18)]
        func wait(_ interval: TimeInterval) {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: interval))
        }
        let stack = panel.subviews.first as! NSStackView
        func fills() -> [CALayer] {
            let cards = stack.arrangedSubviews.compactMap { $0 as? ClickableCard }
            return cards.flatMap { $0.progressBars }.map { $0.layer!.sublayers!.first! }
        }
        func widths() -> [CGFloat] {
            fills().map { ($0.presentation() ?? $0).bounds.width }
        }
        func checkSettled(_ percentages: [CGFloat]) {
            let values = widths()
            precondition(values.count == percentages.count)
            for (value, pct) in zip(values, percentages) {
                precondition(abs(value - 276 * pct / 100) < 0.5, "进度条终值不正确")
            }
            precondition(fills().allSatisfy { $0.animation(forKey: "fillWidth") == nil })
        }
        let expected: [CGFloat] = [37, 62, 74, 29, 51, 18]
        for corner: PanelCorner? in [.right, nil, .left] {
            panel.notchInset = corner == nil ? 30 : 0
            panel.render(data, updated: Date())
            let height = panel.fittingSize.height
            let x = corner == nil ? screen.midX - 175 : (corner == .right ? screen.maxX - 350 : screen.minX)
            let y = preview ? screen.maxY - height : screen.maxY + 900
            window.setFrame(CGRect(x: x, y: y, width: 350, height: height), display: false)
            host.layoutSubtreeIfNeeded()
            let capsule = CGRect(x: 95, y: height - 30, width: 160, height: 30)
            var completed = 0
            var generation = 0
            func play(_ opening: Bool, reduced: Bool = false) {
                generation += 1
                let token = generation
                panel.transition(corner: corner, capsule: capsule, opening: opening, reduceMotion: reduced) {
                    guard generation == token else { return }
                    completed += 1
                    if !opening { window.orderOut(nil) }
                    panel.clearTransition()
                }
                if opening { window.orderFrontRegardless() }
                CATransaction.flush()
            }
            play(true)
            if preview {
                wait(1.55)
                play(false)
                wait(0.5)
                continue
            }
            wait(0.055)
            precondition(fills().allSatisfy { $0.animation(forKey: "fillWidth")?.duration == 0.60 })
            let initial = widths()
            print("start", initial)
            precondition(initial.count == 6 && initial.allSatisfy { $0 < 0.5 }, "入场前进度条应为零")
            wait(0.105)
            let mask = panel.layer!.mask!.presentation()!
            let frame = mask.frame
            let glow = panel.layer!.sublayers!.compactMap { $0 as? CAGradientLayer }.first!
            let cards = stack.arrangedSubviews.compactMap { $0 as? ClickableCard }
            let opacity = cards.map { $0.layer!.presentation()!.opacity }
            print("sample", frame, "rim", glow.presentation()!.opacity, "cards", opacity)
            precondition(abs(frame.maxY - height) < 1 && frame.height < height && frame.width > 170)
            let anchor = corner == nil ? frame.midX : (corner == .right ? frame.maxX : frame.minX)
            precondition(abs(anchor - (corner == nil ? 175 : (corner == .right ? 350 : 0))) < 1)
            let edge = glow.presentation()!.mask!.frame
            precondition(glow.presentation()!.opacity > 0)
            precondition(abs(edge.width - frame.width) < 1 && abs(edge.height - frame.height) < 1)
            precondition(opacity.count == 3 && opacity[0] > opacity[2])
            wait(0.15)
            let moving = widths()
            print("filling", moving)
            precondition(moving[0] > 0 && moving[0] < 276 * 0.37)
            precondition(moving[0] / 37 > moving[4] / 51, "卡片应依次开始填充")
            wait(0.12)
            let later = widths()
            precondition(zip(moving, later).allSatisfy { $0 <= $1 } && later[4] > moving[4])
            // 外框已落定时进度条仍在填充，最后一行还有额外的入场延迟。
            wait(0.15)
            precondition(!panel.isTransitioning && widths()[4] < 276 * 0.51)
            wait(0.47)
            checkSettled(expected)
            precondition(completed == 1 && !panel.isTransitioning && glow.superlayer == nil)
            precondition(cards.allSatisfy { $0.layer!.animation(forKey: "arrival") == nil })
            // 同值、变值刷新都不应重播入场动画。
            for pct in [37.0, 83.0] {
                panel.render([service("Codex", pct, 62)] + data.dropFirst(), updated: Date())
                host.layoutSubtreeIfNeeded()
                CATransaction.flush()
                wait(0.04)
                checkSettled([CGFloat(pct), 62, 74, 29, 51, 18])
            }
            play(false)
            precondition(panel.layer?.mask?.animation(forKey: "bounds.size.height")?.duration == 0.45)
            precondition(stack.layer?.animation(forKey: "contentFade")?.duration == 0.45)
            wait(0.55)
            precondition(completed == 2 && !window.isVisible && !panel.isTransitioning)

            play(true)
            wait(0.11)
            precondition(widths().allSatisfy { $0 < 0.5 }, "完整收起后再次打开应从零开始")
            let before = panel.layer!.mask!.presentation()!.frame
            play(false)
            let after = panel.layer!.mask!.presentation()!.frame
            print("reverse", before, after)
            precondition(abs(before.height - after.height) < 8)
            wait(0.07)
            panel.render(data, updated: Date())
            host.layoutSubtreeIfNeeded()
            play(true)
            wait(0.55)
            precondition(completed == 3 && window.isVisible && !panel.isTransitioning)
            checkSettled(expected)
            play(false, reduced: true)
            play(true, reduced: true)
            checkSettled(expected)
            precondition(window.isVisible && !panel.isTransitioning && completed == 5)
            play(false, reduced: true)
            precondition(!window.isVisible && completed == 6)

            // 同一轮事件中连续改变方向，随后切到减少动态效果。
            panel.render([], updated: Date())
            host.layoutSubtreeIfNeeded()
            play(true)
            play(false)
            play(true)
            wait(0.06)
            play(false, reduced: true)
            wait(0.52)
            precondition(!window.isVisible && completed == 7 && !panel.isTransitioning)
            precondition(stack.layer!.animation(forKey: "contentFade") == nil)
            precondition(panel.layer!.cornerRadius == 22)
            precondition(!panel.layer!.sublayers!.contains { $0 is CAGradientLayer })
        }
        guard !preview else { return }
        let balance = BalanceInfo(currency: "CNY", total: "50", granted: "0", toppedUp: "50",
                                  isAvailable: true, month: nil,
                                  monthSpent: QuotaDisplayPreferences.deepseekMonthlyBudget * 0.6,
                                  trackedDays: nil, monthComplete: nil)
        let deepseek = QuotaService(id: "deepseek", name: "DeepSeek", plan: "", status: "ok", detail: "",
                                    metrics: [], url: "", sampledAt: nil, balance: balance)
        panel.render([service("Codex", 0, 125), deepseek], updated: Date())
        host.layoutSubtreeIfNeeded()
        panel.transition(corner: .right, capsule: .zero, opening: true, reduceMotion: false) {}
        window.orderFrontRegardless()
        CATransaction.flush()
        wait(0.32)
        let sample = widths()
        precondition(sample.count == 3 && sample[0] == 0 && sample[1] > 0 && sample[1] < 276)
        precondition(sample[2] > 0 && sample[2] < 276 * 0.6)
        panel.transition(corner: .right, capsule: .zero, opening: false, reduceMotion: true) {}
        CATransaction.flush()
        wait(0.04)
        checkSettled([0, 100, 60])
        window.orderOut(nil)
        print("Panel motion tests passed")
    }
}
