#if os(iOS)
import ActivityKit
import UIKit

/// Keeps the Live Activity in step while the app runs, and tells the Mac where to push when it doesn't.
@MainActor
final class Island {
    static let shared = Island()
    private var start: String?
    private var watched: Set<String> = []
    /// Swiped away while agents work: it stays away until they're all done.
    private var muted = false
    private var settling: Task<Void, Never>?
    private var store: Store { .shared }

    private var current: Activity<Live>? {
        Activity<Live>.activities.last { $0.activityState == .active || $0.activityState == .stale }
    }

    /// Runs at every launch, also when iOS starts the app in the background because the Mac began an activity.
    func watch() {
        Live.answer = { [weak self] in await self?.answer($0, $1, $2) }
        guard !Store.demo else { return sync() }
        Task {
            for await token in Activity<Live>.pushToStartTokenUpdates {
                start = hex(token)
                await deliver()
            }
        }
        for a in Activity<Live>.activities { follow(a) }
        Task { for await a in Activity<Live>.activityUpdates { follow(a) } }
    }

    private func follow(_ a: Activity<Live>) {
        guard watched.insert(a.id).inserted else { return }
        Task { for await _ in a.pushTokenUpdates { await deliver() } }
        Task {
            for await state in a.activityStateUpdates where state == .dismissed || state == .ended {
                if state == .dismissed, current == nil, Live.ContentState(store.metas).busy { muted = true }
                report()
            }
        }
    }

    private func hex(_ d: Data) -> String { d.map { String(format: "%02x", $0) }.joined() }

    /// Tells the Mac this phone's tokens, over whatever connection there is.
    func report() {
        guard !Store.demo, let device = store.token else { return }
        store.send(.live(device: device, start: start, update: current?.pushToken.map(hex), sandbox: Store.sandbox))
    }

    /// The same, from the background: connects first, and stays awake until it's sent.
    private func deliver() async {
        await awake {
            guard await self.store.reach() else { return }
            self.report()
            try? await Task.sleep(for: .seconds(1))
        }
    }

    private func awake(_ work: @escaping @MainActor () async -> Void) async {
        var id = UIBackgroundTaskIdentifier.invalid
        let end = { if id != .invalid { UIApplication.shared.endBackgroundTask(id); id = .invalid } }
        id = UIApplication.shared.beginBackgroundTask { MainActor.assumeIsolated { end() } }
        await work()
        end()
    }

    /// Brings the activity in line with the chats. Only what the Mac said since connecting counts, not the cached list.
    func sync() {
        guard store.fresh else { return }
        let state = Live.ContentState(store.metas)
        let content = ActivityContent(state: state, staleDate: nil)
        let now = current
        for a in Activity<Live>.activities where a.id != now?.id && a.activityState == .active { Task { await a.end(nil, dismissalPolicy: .immediate) } }
        if state.busy {
            settling?.cancel()
            settling = nil
            if let now {
                if now.content.state != state { Task { await now.update(content) } }
            } else if !muted, UIApplication.shared.applicationState == .active, ActivityAuthorizationInfo().areActivitiesEnabled {
                if let a = try? Activity.request(attributes: Live(), content: content, pushType: Store.demo ? nil : .token) { follow(a) }
            }
        } else if state.rows.isEmpty {
            muted = false
            for a in Activity<Live>.activities { Task { await a.end(nil, dismissalPolicy: .immediate) } }
        } else if let now {
            muted = false
            if now.content.state != state { Task { await now.update(content) } }
            guard settling == nil else { return }
            settling = Task {
                try? await Task.sleep(for: .seconds(Live.settle))
                guard !Task.isCancelled else { return }
                settling = nil
                let last = Live.ContentState(store.metas)
                guard !last.busy else { return }
                await now.end(ActivityContent(state: last, staleDate: nil), dismissalPolicy: last.rows.isEmpty ? .immediate : .after(Date().addingTimeInterval(Live.linger)))
            }
        }
    }

    /// A tap on one of the activity's buttons: sends the answer and waits until the Mac took it, so the
    /// activity has moved on by the time iOS lets the app sleep again.
    private func answer(_ session: String, _ ask: String, _ choice: Live.Choice) async {
        await awake { [self] in
            guard await store.reach() else { return }
            var values: [String: [String]] = [:]
            if let k = choice.key, let v = choice.value { values[k] = [v] }
            store.send(.answer(id: session, ask: ask, accept: choice.accept, values: values))
            for _ in 0..<40 {
                if store.fresh, store.metas.first(where: { $0.id == session })?.ask?.id != ask { break }
                try? await Task.sleep(for: .milliseconds(200))
            }
            sync()
            try? await Task.sleep(for: .milliseconds(300))
        }
    }
}
#endif
