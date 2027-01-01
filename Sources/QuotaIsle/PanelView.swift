import AppKit

enum PanelCorner { case left, right }

// 下拉面板的内容视图：标题 + 服务卡片
final class PanelView: NSView {
    #if QUOTA_LIVE_ACTIVITIES
    var openActivityDetails: (() -> Void)?
    @objc private func showActivityDetails() { openActivityDetails?() }
    #endif
    private let stack = NSStackView()
    private let panelRadius: CGFloat = 22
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
        layer?.cornerRadius = panelRadius
        layer?.maskedCorners = [.layerMinXMinYCorner, .layerMaxXMinYCorner,
                                 .layerMinXMaxYCorner, .layerMaxXMaxYCorner]

        stack.wantsLayer = true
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

    // 遮罩和光边共用同一条轨迹。折返时保留上一帧几何，避免跳回起点。
    private var rim: CAGradientLayer?
    private var initialFrame: CGRect?
    var isTransitioning: Bool { layer?.mask != nil }

    func transition(corner: PanelCorner?, capsule: CGRect, opening: Bool, reduceMotion: Bool,
                    completion: @escaping () -> Void) {
        guard !reduceMotion, let shell = layer, !bounds.isEmpty else {
            clearTransition()
            for card in cards { card.finishProgress() }
            completion()
            return
        }
        let pivot: CGFloat = corner == .left ? 0 : (corner == .right ? 1 : 0.5)
        let top: CGFloat = isFlipped ? 0 : 1
        let size = corner == nil
            ? CGSize(width: min(bounds.width, capsule.width), height: min(bounds.height, capsule.height))
            : CGSize(width: 26, height: 26)
        let compact = CGRect(x: (bounds.width - size.width) * pivot,
                             y: corner == nil ? capsule.minY : (bounds.height - size.height) * top,
                             width: size.width, height: size.height)
        let interrupted = isTransitioning
        let visible = shell.mask?.presentation()
        let start = visible?.frame ?? initialFrame ?? (opening ? compact : bounds)
        let end = opening ? bounds : compact
        let radius = visible?.cornerRadius ?? min(start.height / 2, panelRadius)
        let duration = opening ? (interrupted ? 0.24 : 0.46) : 0.45
        let fromLight = rim?.presentation()?.opacity ?? 0
        let locations = rim?.presentation()?.locations
        let contentOpacity = stack.layer?.presentation()?.opacity ?? (opening ? 0 : 1)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        CATransaction.setCompletionBlock(completion)
        rim?.removeFromSuperlayer()
        initialFrame = start
        // 动画中由遮罩独自裁圆角，避免小胶囊的光边被面板原有圆角裁掉。
        shell.cornerRadius = 0

        let mask = CALayer()
        mask.backgroundColor = NSColor.black.cgColor
        shell.mask = mask
        let outline = CALayer()
        let light = makeRim(outline: outline, mirrored: corner == .right, opening: opening,
                            duration: duration, fromLight: fromLight, locations: locations)
        shell.addSublayer(light)
        rim = light

        let quick = CAMediaTimingFunction(controlPoints: 0.08, 0.96, 0.18, 1)
        let unfold = CAMediaTimingFunction(controlPoints: 0.38, 0, 0.16, 1)
        for part in [mask, outline] {
            part.contentsScale = shell.contentsScale
            part.anchorPoint = CGPoint(x: pivot, y: top)
            part.bounds = CGRect(origin: .zero, size: end.size)
            part.position = CGPoint(x: end.minX + pivot * end.width, y: end.minY + top * end.height)
            part.cornerRadius = opening ? panelRadius : compact.height / 2

            func move(_ key: String, _ from: CGFloat, _ to: CGFloat, _ curve: CAMediaTimingFunction) {
                guard from != to else { return }
                let animation = CABasicAnimation(keyPath: key)
                animation.fromValue = from
                animation.toValue = to
                animation.duration = duration
                animation.timingFunction = curve
                part.add(animation, forKey: key)
            }
            move("bounds.size.width", start.width, end.width, opening ? quick : unfold)
            move("bounds.size.height", start.height, end.height, opening ? unfold : quick)
            move("position.x", start.minX + pivot * start.width, part.position.x, quick)
            move("position.y", start.minY + top * start.height, part.position.y, quick)
            move("cornerRadius", radius, part.cornerRadius, unfold)
        }
        // 先让标题获得足够宽度。收起时先隐去文字，避免缩到一半仍能看见残字。
        let fade = CAKeyframeAnimation(keyPath: "opacity")
        if opening {
            fade.values = interrupted ? [contentOpacity, 1] : [0, 0, 1]
            fade.keyTimes = interrupted ? [0, 1] : [0, 0.34, 1]
            fade.duration = 0.15
        } else {
            fade.values = [contentOpacity, 0, 0]
            fade.keyTimes = [0, 0.38, 1]
            fade.duration = duration
        }
        stack.layer?.add(fade, forKey: "contentFade")
        CATransaction.commit()

        // 填充可以晚于外框结束，不延迟窗口阴影恢复和鼠标轮询。
        if opening && !interrupted { revealCards(from: pivot) }
    }

    private func makeRim(outline: CALayer, mirrored: Bool, opening: Bool, duration: TimeInterval,
                         fromLight: Float, locations: [NSNumber]?) -> CAGradientLayer {
        let light = CAGradientLayer()
        light.frame = bounds
        light.zPosition = 1
        light.startPoint = CGPoint(x: mirrored ? 1 : 0, y: 1)
        light.endPoint = CGPoint(x: mirrored ? 0 : 1, y: 0)
        light.colors = [
            NSColor(srgbRed: 0.42, green: 0.28, blue: 1, alpha: 1).cgColor,
            NSColor(srgbRed: 0.23, green: 0.86, blue: 1, alpha: 1).cgColor,
            NSColor(srgbRed: 0.87, green: 1, blue: 1, alpha: 1).cgColor,
            NSColor(srgbRed: 0.55, green: 0.39, blue: 1, alpha: 1).cgColor,
            NSColor(srgbRed: 1, green: 0.48, blue: 0.82, alpha: 1).cgColor
        ]
        outline.borderWidth = 1.6
        outline.borderColor = NSColor.white.cgColor
        outline.shadowColor = NSColor.white.cgColor
        outline.shadowOffset = .zero
        outline.shadowOpacity = 0.95
        outline.shadowRadius = 5
        light.mask = outline
        light.opacity = 0

        let sweep = CABasicAnimation(keyPath: "locations")
        let early: [NSNumber] = [0, 0.08, 0.19, 0.36, 1]
        let late: [NSNumber] = [0, 0.58, 0.81, 0.94, 1]
        sweep.fromValue = locations ?? (opening ? early : late)
        sweep.toValue = opening ? late : early
        sweep.duration = duration
        light.add(sweep, forKey: "sweep")
        let pulse = CAKeyframeAnimation(keyPath: "opacity")
        pulse.values = [fromLight, opening ? 0.98 : 0.40, 0]
        pulse.keyTimes = [0, 0.30, 1]
        pulse.duration = duration
        light.add(pulse, forKey: "pulse")

        return light
    }

    private var cards: [ClickableCard] {
        stack.arrangedSubviews.compactMap { $0 as? ClickableCard }
    }

    private func revealCards(from pivot: CGFloat) {
        let cards = self.cards
        let now = CACurrentMediaTime()
        CATransaction.begin()
        // 只清理本次入场的卡片，刷新或重新展开时已替换的新卡片不受影响。
        CATransaction.setCompletionBlock {
            for card in cards { card.finishProgress() }
        }
        for (index, card) in cards.enumerated() {
            guard let layer = card.layer else { continue }
            // 卡片多时压缩间隔，整组始终在遮罩落定前完成。
            let delay = 0.10 + Double(index) * min(0.045, 0.10 / Double(max(1, cards.count - 1)))
            let slide = CAKeyframeAnimation(keyPath: "transform")
            let dx = (pivot - 0.5) * 36
            let dy: CGFloat = layer.superlayer?.isGeometryFlipped == true ? -18 : 18
            slide.values = [
                NSValue(caTransform3D: CATransform3DMakeTranslation(dx, dy, 0)),
                NSValue(caTransform3D: CATransform3DMakeTranslation(-dx * 0.08, -dy * 0.10, 0)),
                NSValue(caTransform3D: CATransform3DIdentity)
            ]
            slide.keyTimes = [0, 0.67, 1]
            slide.timingFunctions = [.init(name: .easeOut), .init(name: .easeInEaseOut)]
            slide.duration = 0.25
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 0
            fade.toValue = 1
            fade.duration = 0.14
            let arrival = CAAnimationGroup()
            arrival.animations = [slide, fade]
            arrival.beginTime = layer.convertTime(now, from: nil) + delay
            arrival.fillMode = .backwards
            arrival.duration = slide.duration
            layer.add(arrival, forKey: "arrival")
            for (row, bar) in card.progressBars.enumerated() {
                bar.animateFill(at: now + delay + 0.06 + min(Double(row) * 0.025, 0.06))
            }
        }
        CATransaction.commit()
    }

    func clearTransition() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.mask = nil
        layer?.cornerRadius = panelRadius
        stack.layer?.removeAnimation(forKey: "contentFade")
        rim?.removeFromSuperlayer()
        rim = nil
        initialFrame = nil
        for view in stack.arrangedSubviews { view.layer?.removeAnimation(forKey: "arrival") }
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
                v.addArrangedSubview(makeMetricRow(m, in: card))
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

            metricBox.addArrangedSubview(card.makeProgressBar(usedPct: pct))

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

    private func makeMetricRow(_ m: QuotaMetric, in card: ClickableCard) -> NSView {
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
            row.addArrangedSubview(card.makeProgressBar(usedPct: pct))
        }
        return row
    }
}

// 进度条：已用部分着色(<70%绿, <90%黄, 否则红)
final class ProgressBar: NSView {
    static func color(for usedPct: Double) -> NSColor {
        usedPct < 70 ? .systemGreen : (usedPct < 90 ? .systemYellow : .systemRed)
    }

    private let fraction: CGFloat
    private let fill = CALayer()

    init(usedPct: Double) {
        fraction = CGFloat(min(100, max(0, usedPct)) / 100)
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor(white: 1, alpha: 0.12).cgColor
        layer?.cornerRadius = 2.5
        fill.anchorPoint = CGPoint(x: 0, y: 0.5)
        fill.backgroundColor = Self.color(for: usedPct).cgColor
        fill.cornerRadius = 2.5
        layer?.addSublayer(fill)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        fill.position = CGPoint(x: bounds.minX, y: bounds.midY)
        fill.bounds = CGRect(x: 0, y: 0, width: bounds.width * fraction, height: bounds.height)
        CATransaction.commit()
    }

    // 模型层始终是实际用量，只有入场时展示层从零增长。延迟期间也保持零宽。
    func animateFill(at time: CFTimeInterval) {
        guard fill.bounds.width > 0 else { return }
        let animation = CABasicAnimation(keyPath: "bounds.size.width")
        animation.fromValue = 0
        animation.toValue = fill.bounds.width
        animation.beginTime = fill.convertTime(time, from: nil)
        animation.fillMode = .backwards
        animation.duration = 0.60
        animation.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 0.68, 0.28, 1)
        fill.add(animation, forKey: "fillWidth")
    }

    func finishFill() {
        fill.removeAnimation(forKey: "fillWidth")
    }
}

// 可点击卡片
final class ClickableCard: NSView {
    private(set) var progressBars: [ProgressBar] = []

    func makeProgressBar(usedPct: Double) -> ProgressBar {
        let bar = ProgressBar(usedPct: usedPct)
        bar.translatesAutoresizingMaskIntoConstraints = false
        bar.widthAnchor.constraint(equalToConstant: 276).isActive = true
        bar.heightAnchor.constraint(equalToConstant: 5).isActive = true
        progressBars.append(bar)
        return bar
    }

    func finishProgress() {
        for bar in progressBars { bar.finishFill() }
    }

    private let url: String
    private let action: (String) -> Void
    init(url: String, action: @escaping (String) -> Void) {
        self.url = url; self.action = action; super.init(frame: .zero)
    }
    required init?(coder: NSCoder) { fatalError() }
    override func mouseUp(with event: NSEvent) { action(url) }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }
}
