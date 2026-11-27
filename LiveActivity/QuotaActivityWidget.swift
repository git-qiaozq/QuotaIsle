import ActivityKit
import SwiftUI
import WidgetKit

@main
struct QuotaActivityWidget: Widget {
    private let dashboard = URL(string: "quotaisle://quotas")

    var body: some WidgetConfiguration {
        ActivityConfiguration(for: QuotaActivityAttributes.self) { context in
            VStack(alignment: .leading, spacing: 6) {
                Text(context.attributes.providerName + " · " + context.attributes.metric).font(.headline)
                Text(context.state.value).monospacedDigit()
                details(context)
            }.padding().widgetURL(dashboard)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) { Text(context.attributes.providerName).font(.headline) }
                DynamicIslandExpandedRegion(.trailing) { Text(context.state.value).monospacedDigit() }
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(alignment: .leading) {
                        Text(context.attributes.metric)
                        details(context)
                        if let dashboard { Link("查看全部额度", destination: dashboard) }
                    }
                }
            } compactLeading: {
                Text(String(context.attributes.providerName.prefix(2))).font(.caption.bold())
            } compactTrailing: {
                Text(context.state.value).font(.caption).monospacedDigit().lineLimit(1)
            } minimal: {
                if context.isStale || context.state.unavailable {
                    Image(systemName: "clock")
                } else if let remaining = context.state.remaining {
                    Gauge(value: remaining / 100) {
                        Image(systemName: remaining < 10 ? "exclamationmark" : "gauge")
                    }.gaugeStyle(.accessoryCircularCapacity)
                } else {
                    Image(systemName: "creditcard")
                }
            }.widgetURL(dashboard)
        }
    }

    @ViewBuilder
    private func details(_ context: ActivityViewContext<QuotaActivityAttributes>) -> some View {
        if context.state.unavailable || context.isStale {
            Text("上次采集 \(context.state.sampledAt.formatted(date: .abbreviated, time: .shortened))").font(.caption)
        }
        if let reset = context.state.resetsAt, reset > Date() {
            let start = min(Date(), reset)
            HStack {
                Text("距重置")
                Text(timerInterval: start...reset, countsDown: true).monospacedDigit()
            }.font(.caption)
        }
    }
}
