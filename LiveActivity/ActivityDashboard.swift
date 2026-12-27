import SwiftUI

struct PlatformRow: Identifiable {
    let id: String
    let name: String
    var service: QuotaService?
    var sampledAt: Date?
    var issue: String?

    var readings: [QuotaReading] {
        guard let service else { return [] }
        if let balance = service.balance {
            let amount = Decimal(string: balance.total, locale: Locale(identifier: "en_US_POSIX"))
            let value = amount?.formatted(.currency(code: balance.currency).precision(.fractionLength(2))) ?? "\(balance.currency) \(balance.total)"
            var list = [QuotaReading(label: "账户余额", value: value, remaining: nil, resetsAt: nil)]
            if let spent = balance.monthSpent {
                let budget = QuotaDisplayPreferences.deepseekMonthlyBudget
                let pct = budget > 0 ? (spent / budget) * 100 : 0
                let remaining = min(100, max(0, 100 - pct))
                let sym = balance.currency.uppercased() == "USD" ? "$" : "¥"
                let budgetText = budget.truncatingRemainder(dividingBy: 1) == 0
                    ? String(format: "%.0f", budget)
                    : String(format: "%.2f", budget)
                let spentText = String(format: "%@%.2f / %@%@", sym, max(0, spent), sym, budgetText)
                list.append(QuotaReading(label: "本月消费", value: spentText, remaining: remaining, resetsAt: nil, legacyReset: "1号重置"))
            }
            return list
        }
        return service.metrics.compactMap { metric in
            let remaining = metric.usedPct.map { min(100, max(0, 100 - $0)) }
            guard let value = remaining.map({ String(format: "余 %.0f%%", $0) }) ?? metric.text else { return nil }
            return QuotaReading(label: metric.label, value: value, remaining: remaining,
                                resetsAt: metric.resetAt.flatMap { $0 > 0 ? Date(timeIntervalSince1970: $0) : nil },
                                legacyReset: metric.reset)
        }
    }
}

struct QuotaReading: Identifiable {
    var id: String { label }
    let label: String
    let value: String
    let remaining: Double?
    let resetsAt: Date?
    var legacyReset: String? = nil
}

final class ActivityQuotaStore: ObservableObject {
    @Published var rows: [PlatformRow] = QuotaDisplayPreferences.orderedCards.map { PlatformRow(id: $0.id, name: $0.name) }
    @Published var refreshing = false
    @Published var activityID: String?
    @Published var activityMessage: String?
    func apply(_ results: [QuotaService], at now: Date = Date()) {
        let previous = rows
        rows = QuotaDisplayPreferences.orderedCards.map { option in
            var row = previous.first { $0.id == option.id } ?? PlatformRow(id: option.id, name: option.name)
            guard let service = results.first(where: { $0.id == option.id }) else {
                row.issue = "采集器未返回数据"
                return row
            }
            if service.isOK {
                row.service = service
                row.sampledAt = service.sampledAt.map(Date.init(timeIntervalSince1970:)) ?? now
                row.issue = service.detail.contains("上次结果") ? service.detail : nil
            } else {
                row.issue = service.detail.isEmpty ? "暂时无法读取" : service.detail
                if row.service == nil { row.service = service }
            }
            return row
        }
        refreshing = false
    }
    func reorder() {
        let previous = rows
        rows = QuotaDisplayPreferences.orderedCards.compactMap { option in previous.first { $0.id == option.id } }
    }
}

struct ActivityDashboard: View {
    @ObservedObject var store: ActivityQuotaStore
    let refresh: () -> Void
    let settings: () -> Void
    let follow: ((PlatformRow, QuotaReading) -> Void)?
    let stop: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 9) {
                Image(systemName: "gauge.with.dots.needle.67percent").imageScale(.large)
                Text("额度岛").font(.title3.bold())
                Spacer()
                Button(action: refresh) { Image(systemName: "arrow.clockwise") }
                    .disabled(store.refreshing).help("刷新额度").accessibilityLabel("刷新额度")
                Button(action: settings) { Image(systemName: "gearshape") }
                    .help("设置").accessibilityLabel("设置")
            }.buttonStyle(.borderless).padding(14)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(store.rows) { row in
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text(row.name).font(.headline)
                                Spacer()
                                if let service = row.service, let url = URL(string: service.url), url.scheme == "https" {
                                    Link(destination: url) { Image(systemName: "arrow.up.right") }
                                        .accessibilityLabel("打开 \(row.name) 用量页面")
                                }
                            }
                            ForEach(row.readings) { reading in
                                HStack {
                                    Text(reading.label).foregroundStyle(.secondary)
                                    Spacer()
                                    if let reset = reading.resetsAt {
                                        Text(reset > Date() ? reset.formatted(.relative(presentation: .numeric, unitsStyle: .abbreviated)) + "重置" : "待更新")
                                            .foregroundStyle(.secondary).help(reset.formatted() + " 重置")
                                    } else if let reset = reading.legacyReset, !reset.isEmpty {
                                        Text(reset).foregroundStyle(.secondary)
                                    }
                                    Text(reading.value).monospacedDigit().fontWeight(.semibold)
                                    if let follow, row.issue == nil, row.sampledAt != nil {
                                        Button { follow(row, reading) } label: { Image(systemName: "pin") }
                                            .buttonStyle(.borderless).help("在实时活动中关注")
                                            .accessibilityLabel("关注 \(row.name) \(reading.label)")
                                    }
                                }.font(.callout)
                            }
                            if let balance = row.service?.balance {
                                Text("充值 \(balance.currency) \(balance.toppedUp) · 赠送 \(balance.currency) \(balance.granted)")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            if let issue = row.issue {
                                Text(issue).font(.caption).foregroundStyle(.secondary)
                            } else if row.readings.isEmpty {
                                Text(row.service?.detail ?? "正在读取…").font(.caption).foregroundStyle(.secondary)
                            }
                            if let date = row.sampledAt {
                                Text("采集于 \(date.formatted(date: .abbreviated, time: .shortened))")
                                    .font(.caption2).foregroundStyle(.secondary)
                            }
                        }.padding(.vertical, 10)
                        Divider()
                    }
                }.padding(.horizontal, 14)
            }
            HStack {
                Text(store.refreshing ? "正在刷新…" : "共 \(store.rows.count) 个平台")
                Spacer()
                if store.activityID != nil { Button("结束关注", action: stop) }
            }.font(.caption).padding(12)
            if let message = store.activityMessage {
                Text(message).font(.caption).foregroundStyle(.secondary).padding(.bottom, 8)
            }
        }.frame(width: 362)
    }
}
