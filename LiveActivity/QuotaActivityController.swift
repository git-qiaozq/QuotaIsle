import ActivityKit
import Foundation

@available(macOS 27.3, *)
@MainActor
final class QuotaActivityController {
    static let shared = QuotaActivityController()
    private typealias Session = Activity<QuotaActivityAttributes>
    private var current: Session?
    private weak var store: ActivityQuotaStore?
    private var observation: Task<Void, Never>?
    private var expiry: Timer?
    private var updates: Task<Void, Never>?

    func restore(store: ActivityQuotaStore) {
        self.store = store
        let sessions = Session.activities
        if let session = sessions.first(where: { $0.attributes.endsAt > Date() && ($0.activityState == .active || $0.activityState == .stale) }) {
            attach(session)
        }
        for session in sessions where session.id != current?.id {
            Task { await session.end(nil, dismissalPolicy: .immediate) }
        }
    }

    func start(row: PlatformRow, reading: QuotaReading, store: ActivityQuotaStore) {
        self.store = store
        guard ActivityAuthorizationInfo().areActivitiesEnabled else {
            store.activityMessage = "请在系统设置中允许 QuotaIsle 显示实时活动。"
            return
        }
        guard let sampled = row.sampledAt, row.issue == nil else { return }
        let now = Date()
        let endsAt = min(reading.resetsAt ?? .distantFuture, now.addingTimeInterval(8 * 3600))
        guard endsAt > now else {
            store.activityMessage = "本轮额度已重置，请先刷新。"
            return
        }
        if current?.attributes.providerID == row.id, current?.attributes.metric == reading.label {
            store.activityMessage = "正在关注 \(row.name) · \(reading.label)"
            return
        }
        let attributes = QuotaActivityAttributes(providerID: row.id, providerName: row.name,
                                                 metric: reading.label, endsAt: endsAt)
        let state = QuotaActivityAttributes.ContentState(value: reading.value, remaining: reading.remaining,
                                                         sampledAt: sampled, resetsAt: reading.resetsAt, unavailable: false)
        do {
            let next = try Session.request(attributes: attributes, content: content(state, until: endsAt), pushType: nil)
            stop()
            attach(next)
        } catch {
            store.activityMessage = "无法开始关注 · \(error.localizedDescription)"
        }
    }

    func update(from store: ActivityQuotaStore) {
        guard let session = current else { return }
        let attributes = session.attributes
        guard Date() < attributes.endsAt else { stop(); return }
        let row = store.rows.first { $0.id == attributes.providerID }
        let reading = row?.readings.first { $0.label == attributes.metric }
        let previous = session.content.state
        if let oldReset = previous.resetsAt, let newReset = reading?.resetsAt, abs(oldReset.timeIntervalSince(newReset)) > 90 {
            stop()
            return
        }
        let state = QuotaActivityAttributes.ContentState(value: reading?.value ?? previous.value,
            remaining: reading?.remaining ?? previous.remaining, sampledAt: row?.sampledAt ?? previous.sampledAt,
            resetsAt: reading?.resetsAt ?? previous.resetsAt, unavailable: row?.issue != nil || reading == nil)
        let pending = updates
        updates = Task {
            await pending?.value
            guard !Task.isCancelled, current?.id == session.id, state != session.content.state else { return }
            await session.update(content(state, until: attributes.endsAt))
        }
    }

    private func content(_ state: QuotaActivityAttributes.ContentState, until end: Date) -> ActivityContent<QuotaActivityAttributes.ContentState> {
        ActivityContent(state: state, staleDate: min(end, state.sampledAt.addingTimeInterval(16 * 60)))
    }

    private func attach(_ session: Session) {
        current = session
        store?.activityID = session.id
        store?.activityMessage = "正在关注 \(session.attributes.providerName) · \(session.attributes.metric)"
        expiry = Timer.scheduledTimer(withTimeInterval: max(0.1, session.attributes.endsAt.timeIntervalSinceNow),
                                      repeats: false) { [weak self] _ in
            Task { @MainActor in if self?.current?.id == session.id { self?.stop() } }
        }
        observation = Task {
            for await change in session.activityStateUpdates {
                guard !Task.isCancelled, current?.id == session.id else { break }
                if change == .ended || change == .dismissed { clear(); break }
            }
        }
    }

    private func clear() {
        current = nil
        expiry?.invalidate()
        expiry = nil
        observation?.cancel()
        updates?.cancel()
        updates = nil
        store?.activityID = nil
        store?.activityMessage = nil
    }

    func finishForQuit() async {
        let session = current
        clear()
        if let session { await session.end(nil, dismissalPolicy: .immediate) }
    }

    func stop() {
        let session = current
        clear()
        if let session { Task { await session.end(nil, dismissalPolicy: .immediate) } }
    }
}
