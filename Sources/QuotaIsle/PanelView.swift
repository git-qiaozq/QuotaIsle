import AppKit

// 下拉面板的内容视图：标题 + 三张服务卡片
final class PanelView: NSView {
    #if QUOTA_LIVE_ACTIVITIES
    var openActivityDetails: (() -> Void)?
    @objc private func showActivityDetails() { openActivityDetails?() }
    #endif
    private let stack = NSStackView()
    private var onClickURL: ((String) -> Void)?
    // 顶部留给刘海融合的空白高度;角落触发模式下为 0
    var notchInset: CGFloat {
        didSet {
            layer?.backgroundColor = NSColor(white: notchInset > 0 ? 0 : 0.04, alpha: 1).cgColor
            stack.edgeInsets = NSEdgeInsets(top: notchInset + 14,
                                            left: 16, bottom: 16, right: 16)
        }
    }

    init(onClickURL: @escaping (String) -> Void, notchInset: CGFloat = 0) {
        self.onClickURL = onClickURL
        self.notchInset = notchInset
        super.init(frame: .zero)
        wantsLayer = true
        // 纯黑不透明背景,四角大圆角药丸形(刘海嵌在顶部中央)
        layer?.backgroundColor = NSColor(white: 0.04, alpha: 1).cgColor
        layer?.cornerRadius = 22
        layer?.maskedCorners = [.layerMinXMinYCorner, .layerMaxXMinYCorner,
                                 .layerMinXMaxYCorner, .layerMaxXMaxYCorner]

        stack.orientation = .vertical
        stack.spacing = 10
        // 顶部内边距 = 刘海高度 + 常规间距 → 内容沉到刘海底边以下
        stack.edgeInsets = NSEdgeInsets(top: notchInset + 14,
                                        left: 16, bottom: 16, right: 16)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    var isAnimatingIsland: Bool { layer?.mask != nil }

    func animateIslandMask(capsule: NSRect, opening: Bool, completion: @escaping () -> Void) {
        guard let shell = layer else { completion(); return }
        let full = bounds.size
        let compact = NSSize(width: min(capsule.width, full.width), height: min(capsule.height, full.height))
        let visible = shell.mask?.presentation()
        if shell.mask != nil, visible == nil { completion(); return }  // 在首帧绘制前已折返
        let start = visible?.bounds.size ?? (opening ? compact : full)
        let startRadius = visible?.cornerRadius ?? (opening ? compact.height / 2 : shell.cornerRadius)
        let end = opening ? full : compact
        let endRadius = opening ? shell.cornerRadius : compact.height / 2
        let panelTop = isFlipped ? bounds.minY : bounds.maxY
        let capsuleTop = isFlipped ? capsule.minY : capsule.maxY
        let startY = visible?.position.y ?? (opening ? capsuleTop : panelTop)
        let endY = opening ? panelTop : capsuleTop
        let mask = shell.mask ?? CALayer()

        // 展开时覆盖放大的系统岛，收起时落回静止胶囊。卡片一直按最终尺寸排版。
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        CATransaction.setCompletionBlock(completion)
        mask.removeAllAnimations()
        mask.anchorPoint = CGPoint(x: 0.5, y: isFlipped ? 0 : 1)
        mask.position = CGPoint(x: bounds.midX, y: endY)
        mask.bounds = CGRect(origin: .zero, size: end)
        mask.backgroundColor = NSColor.black.cgColor
        mask.cornerRadius = endRadius
        mask.contentsScale = shell.contentsScale
        shell.mask = mask

        let fast = CAMediaTimingFunction(controlPoints: 0.16, 0.85, 0.25, 1)
        let slow = CAMediaTimingFunction(controlPoints: 0.42, 0, 0.35, 1)
        func animate(_ key: String, from: CGFloat, to: CGFloat, curve: CAMediaTimingFunction) {
            let animation = CABasicAnimation(keyPath: key)
            animation.fromValue = from
            animation.toValue = to
            animation.duration = opening ? 0.36 : 0.24
            animation.timingFunction = curve
            mask.add(animation, forKey: key)
        }
        animate("bounds.size.width", from: start.width, to: end.width, curve: opening ? fast : slow)
        animate("bounds.size.height", from: start.height, to: end.height, curve: opening ? slow : fast)
        if startY != endY { animate("position.y", from: startY, to: endY, curve: .init(name: .easeInEaseOut)) }
        animate("cornerRadius", from: startRadius, to: endRadius, curve: .init(name: .easeInEaseOut))
        CATransaction.commit()
    }

    func clearIslandMask() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.mask?.removeAllAnimations()
        layer?.mask = nil
        CATransaction.commit()
    }

    func render(_ services: [QuotaService], updated: Date, emptyMessage: String = "无法读取数据（probe 脚本未返回）") {
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }

        let title = NSTextField(labelWithString: "套餐用量")
        title.font = .systemFont(ofSize: 13, weight: .semibold)
        title.textColor = .secondaryLabelColor
        stack.addArrangedSubview(title)
        #if QUOTA_LIVE_ACTIVITIES
        if openActivityDetails != nil {
            stack.addArrangedSubview(NSButton(title: "实时活动", target: self, action: #selector(showActivityDetails)))
        }
        #endif

        if services.isEmpty {
            let err = NSTextField(labelWithString: emptyMessage)
            err.font = .systemFont(ofSize: 12)
            err.textColor = .secondaryLabelColor
            stack.addArrangedSubview(err)
        } else {
            for svc in services {
                stack.addArrangedSubview(makeCard(svc))
            }
        }

        let fmt = DateFormatter()
        fmt.dateFormat = "HH:mm:ss"
        let foot = NSTextField(labelWithString: "更新于 \(fmt.string(from: updated)) · 点击卡片打开页面")
        foot.font = .systemFont(ofSize: 10)
        foot.textColor = .tertiaryLabelColor
        stack.addArrangedSubview(foot)
    }

    private func makeCard(_ svc: QuotaService) -> NSView {
        if svc.balance != nil { return makeBalanceCard(svc) }
        let card = ClickableCard(url: svc.url) { [weak self] u in self?.onClickURL?(u) }
        card.wantsLayer = true
        card.layer?.backgroundColor = NSColor(white: 1, alpha: 0.06).cgColor
        card.layer?.cornerRadius = 10
        card.translatesAutoresizingMaskIntoConstraints = false
        card.widthAnchor.constraint(equalToConstant: 300).isActive = true

        let v = NSStackView()
        v.orientation = .vertical
        v.spacing = 6
        v.alignment = .leading
        v.edgeInsets = NSEdgeInsets(top: 10, left: 12, bottom: 10, right: 12)
        v.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(v)
        NSLayoutConstraint.activate([
            v.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            v.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            v.topAnchor.constraint(equalTo: card.topAnchor),
            v.bottomAnchor.constraint(equalTo: card.bottomAnchor),
        ])

        // 头部：圆点 + 名称 + 套餐
        let head = NSStackView()
        head.orientation = .horizontal
        head.spacing = 7
        let dot = NSTextField(labelWithString: svc.isOK ? "🟢" : "🟠")
        dot.font = .systemFont(ofSize: 9)
        let name = NSTextField(labelWithString: svc.name)
        name.font = .systemFont(ofSize: 13, weight: .semibold)
        name.textColor = .labelColor
        let plan = NSTextField(labelWithString: svc.plan)
        plan.font = .systemFont(ofSize: 10)
        plan.textColor = .tertiaryLabelColor
        plan.lineBreakMode = .byTruncatingTail
        head.addArrangedSubview(dot)
        head.addArrangedSubview(name)
        head.addArrangedSubview(plan)
        v.addArrangedSubview(head)

        // 指标
        if svc.metrics.isEmpty {
            let d = NSTextField(labelWithString: svc.detail.isEmpty ? "无可用指标" : svc.detail)
            d.font = .systemFont(ofSize: 11)
            d.textColor = .secondaryLabelColor
            v.addArrangedSubview(d)
        } else {
            for m in svc.metrics {
                v.addArrangedSubview(makeMetricRow(m))
            }
            if !svc.detail.isEmpty {
                let d = NSTextField(labelWithString: svc.detail)
                d.font = .systemFont(ofSize: 9)
                d.textColor = .tertiaryLabelColor
                v.addArrangedSubview(d)
            }
        }
        return card
    }

    // 余额型卡片(DeepSeek):余额数字 + 自然月预算进度条
    private func makeBalanceCard(_ svc: QuotaService) -> NSView {
        guard let b = svc.balance else { return makeCard(svc) }
        let card = ClickableCard(url: svc.url) { [weak self] u in self?.onClickURL?(u) }
        card.wantsLayer = true
        card.layer?.backgroundColor = NSColor(white: 1, alpha: 0.06).cgColor
        card.layer?.cornerRadius = 10
        card.translatesAutoresizingMaskIntoConstraints = false
        card.widthAnchor.constraint(equalToConstant: 300).isActive = true

        let v = NSStackView()
        v.orientation = .vertical
        v.spacing = 6
        v.alignment = .leading
        v.edgeInsets = NSEdgeInsets(top: 10, left: 12, bottom: 10, right: 12)
        v.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(v)
        NSLayoutConstraint.activate([
            v.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            v.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            v.topAnchor.constraint(equalTo: card.topAnchor),
            v.bottomAnchor.constraint(equalTo: card.bottomAnchor),
        ])

        let currency = currencySymbol(b.currency)
        let budget = QuotaDisplayPreferences.deepseekMonthlyBudget
        let budgetText = formatBudgetAmount(budget)

        // 头部:与其它卡片一致(圆点 + 名称 + 套餐),右侧附月预算提示
        let head = NSStackView()
        head.orientation = .horizontal
        head.spacing = 7
        head.translatesAutoresizingMaskIntoConstraints = false
        head.widthAnchor.constraint(equalToConstant: 276).isActive = true
        let dot = NSTextField(labelWithString: svc.isOK ? "🟢" : "🟠")
        dot.font = .systemFont(ofSize: 9)
        let name = NSTextField(labelWithString: svc.name)
        name.font = .systemFont(ofSize: 13, weight: .semibold)
        name.textColor = .labelColor
        let plan = NSTextField(labelWithString: svc.plan)
        plan.font = .systemFont(ofSize: 10)
        plan.textColor = .tertiaryLabelColor
        plan.lineBreakMode = .byTruncatingTail
        head.addArrangedSubview(dot)
        head.addArrangedSubview(name)
        head.addArrangedSubview(plan)
        if b.monthSpent != nil {
            let headSpacer = NSView()
            headSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
            let budgetHint = NSTextField(labelWithString: "月预算 \(currency)\(budgetText)")
            budgetHint.font = .monospacedDigitSystemFont(ofSize: 10, weight: .regular)
            budgetHint.textColor = .tertiaryLabelColor
            head.addArrangedSubview(headSpacer)
            head.addArrangedSubview(budgetHint)
        }
        v.addArrangedSubview(head)

        let total = Double(b.total) ?? 0
        let big = NSTextField(labelWithString: String(format: "%@%.2f", currency, total))
        big.font = .monospacedDigitSystemFont(ofSize: 16, weight: .semibold)
        big.textColor = balanceColor(total)
        v.addArrangedSubview(big)

        if b.monthSpent == nil, !svc.detail.isEmpty {
            let state = NSTextField(labelWithString: svc.detail)
            state.font = .systemFont(ofSize: 9)
            state.textColor = .tertiaryLabelColor
            v.addArrangedSubview(state)
        }

        // 自然月消费进度条(与其它平台统一 3 档色阶:<70% 绿, <90% 黄, ≥90% 红)
        if let rawSpent = b.monthSpent {
            let spent = max(0, rawSpent)
            let pct = budget > 0 ? (spent / budget) * 100 : 0
            let tierColor = ProgressBar.color(for: pct)

            let divider = NSView()
            divider.wantsLayer = true
            divider.layer?.backgroundColor = NSColor(white: 1, alpha: 0.07).cgColor
            divider.translatesAutoresizingMaskIntoConstraints = false
            divider.widthAnchor.constraint(equalToConstant: 276).isActive = true
            divider.heightAnchor.constraint(equalToConstant: 1).isActive = true
            v.addArrangedSubview(divider)

            let metricBox = NSStackView()
            metricBox.orientation = .vertical
            metricBox.spacing = 4
            metricBox.alignment = .leading

            let top = NSStackView()
            top.orientation = .horizontal
            top.spacing = 6
            top.alignment = .firstBaseline
            top.translatesAutoresizingMaskIntoConstraints = false
            top.widthAnchor.constraint(equalToConstant: 276).isActive = true

            let spentLabel = NSTextField(labelWithString: "本月消费")
            spentLabel.font = .systemFont(ofSize: 11)
            spentLabel.textColor = .secondaryLabelColor

            let amountLabel = NSTextField(labelWithString: String(
                format: "%@%.2f / %@%@", currency, spent, currency, budgetText))
            amountLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
            amountLabel.textColor = .labelColor

            let pctText = pct > 100
                ? String(format: "%.0f%% 超支", pct)
                : String(format: "%.1f%%", pct)
            let pctLabel = NSTextField(labelWithString: pctText)
            pctLabel.font = .monospacedDigitSystemFont(ofSize: 10, weight: .semibold)
            pctLabel.textColor = tierColor

            let topSpacer = NSView()
            topSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
            top.addArrangedSubview(spentLabel)
            top.addArrangedSubview(topSpacer)
            top.addArrangedSubview(amountLabel)
            top.addArrangedSubview(pctLabel)
            metricBox.addArrangedSubview(top)

            let bar = ProgressBar(usedPct: pct)
            bar.translatesAutoresizingMaskIntoConstraints = false
            bar.widthAnchor.constraint(equalToConstant: 276).isActive = true
            bar.heightAnchor.constraint(equalToConstant: 5).isActive = true
            metricBox.addArrangedSubview(bar)

            v.addArrangedSubview(metricBox)

            // 底栏:左为实时/统计周期说明,右为剩余或超支金额
            let foot = NSStackView()
            foot.orientation = .horizontal
            foot.spacing = 8
            foot.translatesAutoresizingMaskIntoConstraints = false
            foot.widthAnchor.constraint(equalToConstant: 276).isActive = true

            var leftParts: [String] = []
            if !svc.detail.isEmpty { leftParts.append(svc.detail) }
            if b.monthComplete == true {
                leftParts.append("1号重置")
            } else if let days = b.trackedDays, days > 0 {
                leftParts.append("本月已统计 \(days) 天")
            } else {
                leftParts.append("1号重置")
            }
            let footLeft = NSTextField(labelWithString: leftParts.joined(separator: " · "))
            footLeft.font = .systemFont(ofSize: 9)
            footLeft.textColor = .tertiaryLabelColor

            let footRight: NSTextField
            if spent <= budget {
                footRight = NSTextField(labelWithString: String(format: "预算余 %@%.2f", currency, budget - spent))
                footRight.textColor = .tertiaryLabelColor
            } else {
                footRight = NSTextField(labelWithString: String(format: "已超预算 %@%.2f", currency, spent - budget))
                footRight.textColor = .systemRed
            }
            footRight.font = .monospacedDigitSystemFont(ofSize: 9, weight: .regular)

            let footSpacer = NSView()
            footSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
            foot.addArrangedSubview(footLeft)
            foot.addArrangedSubview(footSpacer)
            foot.addArrangedSubview(footRight)
            v.addArrangedSubview(foot)
        }

        return card
    }

    private func formatBudgetAmount(_ amount: Double) -> String {
        if amount.truncatingRemainder(dividingBy: 1) == 0 {
            return String(format: "%.0f", amount)
        }
        return String(format: "%.2f", amount)
    }

    private func currencySymbol(_ code: String) -> String {
        switch code.uppercased() {
        case "CNY", "CNH": return "¥"
        case "USD": return "$"
        default: return code + " "
        }
    }

    private func balanceColor(_ total: Double) -> NSColor {
        switch total {
        case ..<0: return .systemRed
        case 0..<20: return .systemYellow
        case 20..<50: return .systemOrange
        case 50..<100: return .systemBlue
        default: return .systemGreen
        }
    }

    private func makeMetricRow(_ m: QuotaMetric) -> NSView {
        let row = NSStackView()
        row.orientation = .vertical
        row.spacing = 3
        row.alignment = .leading

        let top = NSStackView()
        top.orientation = .horizontal
        let label = NSTextField(labelWithString: m.label)
        label.font = .systemFont(ofSize: 11)
        label.textColor = .secondaryLabelColor

        let valueStr: String
        if let pct = m.usedPct {
            let remain = max(0, 100 - pct)
            var s = String(format: "剩 %.0f%%", remain)
            if let r = m.reset, !r.isEmpty { s += "  ⟳ \(r)" }
            valueStr = s
        } else {
            valueStr = m.text ?? ""
        }
        let value = NSTextField(labelWithString: valueStr)
        value.font = .systemFont(ofSize: 11, weight: .medium)
        value.textColor = .labelColor
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        top.addArrangedSubview(label)
        top.addArrangedSubview(spacer)
        top.addArrangedSubview(value)
        top.translatesAutoresizingMaskIntoConstraints = false
        top.widthAnchor.constraint(equalToConstant: 276).isActive = true
        row.addArrangedSubview(top)

        // 进度条(仅百分比型)
        if let pct = m.usedPct {
            let bar = ProgressBar(usedPct: pct)
            bar.translatesAutoresizingMaskIntoConstraints = false
            bar.widthAnchor.constraint(equalToConstant: 276).isActive = true
            bar.heightAnchor.constraint(equalToConstant: 5).isActive = true
            row.addArrangedSubview(bar)
        }
        return row
    }
}

// 进度条：已用部分着色(<70%绿, <90%黄, 否则红)
final class ProgressBar: NSView {
    static func color(for usedPct: Double) -> NSColor {
        usedPct < 70 ? .systemGreen : (usedPct < 90 ? .systemYellow : .systemRed)
    }

    private let used: Double
    init(usedPct: Double) { self.used = max(0, min(100, usedPct)); super.init(frame: .zero) }
    required init?(coder: NSCoder) { fatalError() }
    override func draw(_ dirtyRect: NSRect) {
        let bg = NSBezierPath(roundedRect: bounds, xRadius: 2.5, yRadius: 2.5)
        NSColor(white: 1, alpha: 0.12).setFill(); bg.fill()
        let w = bounds.width * CGFloat(used / 100.0)
        guard w > 0 else { return }
        let fg = NSBezierPath(roundedRect: NSRect(x: 0, y: 0, width: w, height: bounds.height),
                              xRadius: 2.5, yRadius: 2.5)
        ProgressBar.color(for: used).setFill(); fg.fill()
    }
}

// 可点击卡片
final class ClickableCard: NSView {
    private let url: String
    private let action: (String) -> Void
    init(url: String, action: @escaping (String) -> Void) {
        self.url = url; self.action = action; super.init(frame: .zero)
    }
    required init?(coder: NSCoder) { fatalError() }
    override func mouseUp(with event: NSEvent) { action(url) }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }
}
