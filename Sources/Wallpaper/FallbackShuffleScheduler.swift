import Foundation

@MainActor
final class FallbackShuffleScheduler {
    private static let timerTaskKey = "shuffleTimer"
    private static let lockedRetryDelay: TimeInterval = 30.0

    private struct DisplaySchedule {
        var urls: [URL]
        var settings: ShuffleSettings
        var orderQueue: [URL]
        var currentIndex: Int
        var nextFireDate: Date?

        var currentURL: URL? {
            guard !orderQueue.isEmpty, orderQueue.indices.contains(currentIndex) else {
                return urls.first
            }
            return orderQueue[currentIndex]
        }
    }

    private let now: @MainActor () -> Date
    private let sleep: @MainActor (TimeInterval) async throws -> Void
    private let shuffleURLs: @MainActor ([URL], URL?) -> [URL]
    private let notificationCenter: NotificationCenter
    private let isScreenLocked: @MainActor () -> Bool
    private let onAdvance: @MainActor ([String: URL]) -> Void

    private let cleanup = CleanupBag()
    private var schedules: [String: DisplaySchedule] = [:]
    private var isActive: Bool = false

    init(
        now: @escaping @MainActor () -> Date = Date.init,
        sleep: @escaping @MainActor (TimeInterval) async throws -> Void = { seconds in
            try await Task.sleep(for: .seconds(seconds))
        },
        shuffleURLs: @escaping @MainActor ([URL], URL?) -> [URL] = FallbackShuffleScheduler.defaultShuffle,
        notificationCenter: NotificationCenter = .default,
        isScreenLocked: @escaping @MainActor () -> Bool = { false },
        onAdvance: @escaping @MainActor ([String: URL]) -> Void
    ) {
        self.now = now
        self.sleep = sleep
        self.shuffleURLs = shuffleURLs
        self.notificationCenter = notificationCenter
        self.isScreenLocked = isScreenLocked
        self.onAdvance = onAdvance
    }

    deinit {
        cleanup.cancelAndRemoveAll()
    }

    var activeDisplayUUIDs: Set<String> {
        isActive ? Set(schedules.keys) : []
    }

    func configure(assignments: [String: DisplayWallpaperAssignment], active: Bool) {
        isActive = active
        guard active else {
            cleanup.cancelAndRemoveAll()
            schedules.removeAll()
            return
        }

        ensureClockObserver()

        let currentTime = now()
        var updated: [String: DisplaySchedule] = [:]

        for (uuid, assignment) in assignments {
            guard case let .shuffle(rawURLs, settings) = assignment else {
                continue
            }

            let urls = Self.deduplicatedURLs(rawURLs)
            guard urls.count > 1 else {
                continue
            }

            if let existing = schedules[uuid],
               existing.urls == urls,
               existing.settings == settings
            {
                updated[uuid] = existing
                continue
            }

            let existingCurrent = schedules[uuid]?.currentURL
            var queue = makeQueue(for: urls, order: settings.order, avoidingFirst: nil)
            let startIndex: Int

            switch settings.order {
            case .random:
                if let existingCurrent, let idx = queue.firstIndex(of: existingCurrent) {
                    if idx != 0 {
                        queue.swapAt(0, idx)
                    }
                    startIndex = 0
                } else if existingCurrent == nil,
                          let initialURL = urls.first,
                          let idx = queue.firstIndex(of: initialURL)
                {
                    // Align initial queue[0] with urls.first so currentURL matches what WallpaperApplier applied.
                    if idx != 0 {
                        queue.swapAt(0, idx)
                    }
                    startIndex = 0
                } else {
                    startIndex = 0
                }

            case .sequential:
                if let existingCurrent, let idx = queue.firstIndex(of: existingCurrent) {
                    startIndex = idx
                } else {
                    startIndex = 0
                }
            }

            let nextFire = settings.interval.durationSeconds.map { currentTime.addingTimeInterval($0) }
            updated[uuid] = DisplaySchedule(
                urls: urls,
                settings: settings,
                orderQueue: queue,
                currentIndex: startIndex,
                nextFireDate: nextFire
            )
        }

        schedules = updated
        rescheduleTimer()
    }

    func currentURL(for displayUUID: String) -> URL? {
        guard isActive else { return nil }
        return schedules[displayUUID]?.currentURL
    }

    func resolvedActiveAssignments(
        from assignments: [String: DisplayWallpaperAssignment]
    ) -> [String: URL] {
        var resolved: [String: URL] = [:]
        for (uuid, assignment) in assignments {
            switch assignment {
            case let .single(url):
                resolved[uuid] = url
            case let .shuffle(urls, _):
                if let activeURL = currentURL(for: uuid) ?? urls.first {
                    resolved[uuid] = activeURL
                }
            }
        }
        return resolved
    }

    func handleWake() {
        guard isActive, !schedules.isEmpty else { return }
        guard !isScreenLocked() else {
            rescheduleTimer(minimumDelay: Self.lockedRetryDelay)
            return
        }

        let currentTime = now()
        var updates: [String: URL] = [:]

        for uuid in Array(schedules.keys) {
            guard var schedule = schedules[uuid] else { continue }
            let isOnWake = schedule.settings.interval == .onWake
            let isDue = schedule.nextFireDate.map { $0 <= currentTime } ?? false
            guard isOnWake || isDue else { continue }

            if let nextURL = advance(&schedule, at: currentTime) {
                schedules[uuid] = schedule
                updates[uuid] = nextURL
            }
        }

        if !updates.isEmpty {
            onAdvance(updates)
        }
        rescheduleTimer()
    }

    func handleLogin() {
        guard isActive, !schedules.isEmpty else { return }
        let currentTime = now()
        var updates: [String: URL] = [:]

        for uuid in Array(schedules.keys) {
            guard var schedule = schedules[uuid],
                  schedule.settings.interval == .onLogin
            else {
                continue
            }
            if let nextURL = advance(&schedule, at: currentTime) {
                schedules[uuid] = schedule
                updates[uuid] = nextURL
            }
        }

        if !updates.isEmpty {
            onAdvance(updates)
        }
    }

    func stop() {
        isActive = false
        cleanup.cancelAndRemoveAll()
        schedules.removeAll()
    }

    private func ensureClockObserver() {
        guard !cleanup.hasObservers else { return }
        let token = notificationCenter.addObserver(
            forName: .NSSystemClockDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isActive, !self.schedules.isEmpty else { return }
                self.rescheduleTimer()
            }
        }
        cleanup.addObserver(center: notificationCenter, token: token)
    }

    private func rescheduleTimer(minimumDelay: TimeInterval = 0.05) {
        cleanup.clearTask(forKey: Self.timerTaskKey)

        guard isActive else { return }
        guard let earliestDate = schedules.values.compactMap(\.nextFireDate).min() else {
            return
        }

        let delay = max(minimumDelay, earliestDate.timeIntervalSince(now()))
        let sleepFn = self.sleep
        let task = Task { @MainActor [weak self] in
            do {
                try await sleepFn(delay)
            } catch {
                return
            }
            guard !Task.isCancelled, let self, self.isActive else { return }
            self.fireDueTimers()
        }
        cleanup.setTask(task, forKey: Self.timerTaskKey)
    }

    private func fireDueTimers() {
        guard !isScreenLocked() else {
            rescheduleTimer(minimumDelay: Self.lockedRetryDelay)
            return
        }

        let currentTime = now()
        var updates: [String: URL] = [:]

        for uuid in Array(schedules.keys) {
            guard var schedule = schedules[uuid],
                  let fireDate = schedule.nextFireDate,
                  fireDate <= currentTime.addingTimeInterval(0.05)
            else {
                continue
            }

            if let nextURL = advance(&schedule, at: currentTime) {
                schedules[uuid] = schedule
                updates[uuid] = nextURL
            }
        }

        if !updates.isEmpty {
            onAdvance(updates)
        }
        rescheduleTimer()
    }

    private func advance(_ schedule: inout DisplaySchedule, at currentTime: Date) -> URL? {
        guard !schedule.urls.isEmpty else { return nil }
        let previousURL = schedule.currentURL

        if schedule.currentIndex + 1 < schedule.orderQueue.count {
            schedule.currentIndex += 1
        } else {
            schedule.orderQueue = makeQueue(
                for: schedule.urls,
                order: schedule.settings.order,
                avoidingFirst: previousURL
            )
            schedule.currentIndex = 0
        }

        if let seconds = schedule.settings.interval.durationSeconds {
            schedule.nextFireDate = currentTime.addingTimeInterval(seconds)
        } else {
            schedule.nextFireDate = nil
        }

        return schedule.currentURL
    }

    private func makeQueue(for urls: [URL], order: ShuffleOrder, avoidingFirst previous: URL?) -> [URL] {
        switch order {
        case .sequential:
            return urls
        case .random:
            return shuffleURLs(urls, previous)
        }
    }

    private static func deduplicatedURLs(_ urls: [URL]) -> [URL] {
        var seen: Set<URL> = []
        var result: [URL] = []
        result.reserveCapacity(urls.count)
        for url in urls where seen.insert(url).inserted {
            result.append(url)
        }
        return result
    }

    static func defaultShuffle(_ urls: [URL], avoidingFirst previous: URL?) -> [URL] {
        guard urls.count > 1 else { return urls }
        var shuffled = urls.shuffled()
        if let previous, shuffled.first == previous,
           let swapIndex = shuffled.indices.dropFirst().first(where: { shuffled[$0] != previous })
        {
            shuffled.swapAt(0, swapIndex)
        }
        return shuffled
    }
}
