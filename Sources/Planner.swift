import BackgroundTasks
import UIKit
import UserNotifications

/// 일정마다 알림 시점을 정하고, 응답이 올 때마다 모델을 바로 갱신한다.
///
/// - 일반 일정 (80%): 앱이 깨어날 때마다 지금 context로 확인 확률 p를 예측해 p ≥ θ면 바로 보낸다.
///   마감 30분 전부터는 θ를 0.75배로 조금 낮추고, 끝까지 안 보내면 마감 시각 알림(안전장치)이 나간다.
/// - 탐색 일정 (20%): AI 판단 없이 기간 안 무작위 시각에 보낸다. AI가 고르지 않은 순간의 응답도
///   배워야 모델이 자기 판단에만 맞춰 치우치지 않는다.
enum Planner {
    static let refreshTaskID: String = {
        // 재서명 도구가 이 값을 바꿀 수 있으므로 Info.plist에 실제로 들어 있는 값을 쓴다
        let ids = Bundle.main.object(forInfoDictionaryKey: "BGTaskSchedulerPermittedIdentifiers") as? [String]
        return ids?.first ?? "com.gipum.righttime.refresh"
    }()
    static let exploreRate = 0.2
    static let labelSeconds: TimeInterval = 60
    static let sensorDelay: TimeInterval = 5 * 60   // 센서 기록이 조회 가능해질 때까지 기다리는 시간
    static let cooldown: TimeInterval = 15 * 60
    /// 일정을 넣은 직후에는 앱을 만지고 있어 확률이 높게 나오므로, 이만큼 지나야 보낸다
    static let minDelayAfterAdd: TimeInterval = 15 * 60
    static let categoryID = "reminder"
    static let confirmAction = "confirm"
    static let laterAction = "later"

    // 사용자 학습 모드: 일정과 별개로 하루 몇 번 무작위 시각에 학습 알림을 보내 응답을 더 모은다
    static let learningModeKey = "learningMode"
    static let probesPerDay = 4
    static let probeStartHour = 9
    static let probeEndHour = 22
    static let probeGap: TimeInterval = 45 * 60

    static var learningMode: Bool { UserDefaults.standard.bool(forKey: learningModeKey) }

    private static var store: ReminderStore { .shared }
    private static var model: OnlineModel { .shared }
    private static var running = false

    // MARK: - 알림 종류

    static func registerCategory() {
        let confirm = UNNotificationAction(identifier: confirmAction, title: "확인했어요", options: [])
        let later = UNNotificationAction(identifier: laterAction, title: "지금은 곤란해요", options: [])
        let category = UNNotificationCategory(identifier: categoryID, actions: [confirm, later],
                                              intentIdentifiers: [], options: [.customDismissAction])
        UNUserNotificationCenter.current().setNotificationCategories([category])
    }

    static func notificationID(_ reminderId: String, _ kind: DeliveryKind) -> String {
        "\(reminderId)|\(kind.rawValue)"
    }

    static func parse(_ identifier: String) -> (reminderId: String, kind: DeliveryKind)? {
        let parts = identifier.split(separator: "|").map(String.init)
        guard parts.count == 2, let kind = DeliveryKind(rawValue: parts[1]) else { return nil }
        return (parts[0], kind)
    }

    private static func schedule(_ reminder: Reminder, kind: DeliveryKind, at date: Date) {
        let content = UNMutableNotificationContent()
        content.title = reminder.title
        // 알림 종류(AI·탐색·마감)를 문구로 드러내면 응답이 달라질 수 있어 모두 같은 문구를 쓴다
        content.body = "마감 \(reminder.deadline.formatted(date: .omitted, time: .shortened))까지 할 일이에요."
        content.sound = .default
        content.categoryIdentifier = categoryID
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: max(1, date.timeIntervalSinceNow), repeats: false)
        let request = UNNotificationRequest(identifier: notificationID(reminder.id, kind), content: content, trigger: trigger)
        UNUserNotificationCenter.current().add(request) { error in
            if let error {
                LogStore.shared.add("알림 예약 실패: \(error.localizedDescription)")
            }
        }
    }

    private static func cancel(_ reminderId: String, kinds: [DeliveryKind]) {
        let ids = kinds.map { notificationID(reminderId, $0) }
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: ids)
    }

    // MARK: - 일정 추가·삭제

    static func add(title: String, windowStart: Date, deadline: Date) {
        let now = Date()
        var reminder = Reminder(title: title, windowStart: max(windowStart, now), deadline: deadline)
        if Double.random(in: 0..<1) < exploreRate {
            reminder.explore = true
            let earliest = max(reminder.windowStart, now.addingTimeInterval(minDelayAfterAdd)).timeIntervalSince1970
            let latest = deadline.addingTimeInterval(-60).timeIntervalSince1970
            let at = earliest < latest ? Date(timeIntervalSince1970: .random(in: earliest...latest)) : deadline
            reminder.exploreAt = at
            schedule(reminder, kind: .explore, at: at)
            LogStore.shared.add("일정 추가(탐색): \(title), \(at.formatted(date: .omitted, time: .shortened))에 전달")
        } else {
            schedule(reminder, kind: .failsafe, at: deadline)
            LogStore.shared.add("일정 추가: \(title), AI가 시점 판단, 마감 안전장치 예약")
        }
        store.reminders.append(reminder)
        store.reminders.sort { $0.deadline < $1.deadline }
        store.save()
        wake(reason: "일정 추가")
    }

    static func delete(_ reminderId: String) {
        let all: [DeliveryKind] = [.policy, .explore, .failsafe]
        cancel(reminderId, kinds: all)
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: all.map { notificationID(reminderId, $0) })
        store.reminders.removeAll { $0.id == reminderId }
        store.save()
    }

    static func markDone(_ reminderId: String) {
        guard let i = store.reminderIndex(reminderId) else { return }
        cancel(reminderId, kinds: [.policy, .explore, .failsafe])
        store.reminders[i].status = .done
        store.save()
    }

    // MARK: - 알림 전달·응답 (AppDelegate에서 부름)

    /// 이 전달에 해당하는 샘플을 찾거나 만든다. 일정 상태도 '전달됨'으로 바꾼다.
    @discardableResult
    private static func ensureSample(reminderId: String, kind: DeliveryKind, deliveredAt: Date) -> Int? {
        let title: String
        if let ri = store.reminderIndex(reminderId) {
            if store.reminders[ri].status == .waiting {
                store.reminders[ri].status = .delivered
            }
            title = store.reminders[ri].title
        } else if kind == .probe, let pi = store.probes.firstIndex(where: { $0.id == reminderId }) {
            store.probes[pi].delivered = true
            title = "학습 알림"
        } else {
            return nil
        }
        if let si = store.openSampleIndex(reminderId: reminderId, kind: kind) {
            store.samples[si].deliveredAt = deliveredAt
            return si
        }
        store.samples.append(Sample(reminderId: reminderId, title: title, kind: kind, deliveredAt: deliveredAt))
        return store.samples.count - 1
    }

    static func notificationPresented(identifier: String, at date: Date) {
        guard let parsed = parse(identifier) else { return }
        ensureSample(reminderId: parsed.reminderId, kind: parsed.kind, deliveredAt: date)
        store.save()
    }

    static func handleResponse(identifier: String, action: String, deliveredAt: Date, respondedAt: Date) {
        guard let parsed = parse(identifier),
              let si = ensureSample(reminderId: parsed.reminderId, kind: parsed.kind, deliveredAt: deliveredAt) else { return }
        let rid = parsed.reminderId
        let seconds = respondedAt.timeIntervalSince(store.samples[si].deliveredAt)
        let positive = action == confirmAction || action == UNNotificationDefaultActionIdentifier
        let response: String
        switch action {
        case confirmAction: response = "확인"
        case UNNotificationDefaultActionIdentifier: response = "탭"
        case laterAction: response = "곤란"
        default: response = "지움"
        }
        store.samples[si].respondedAt = respondedAt
        store.samples[si].response = response
        if store.samples[si].label == nil {
            store.samples[si].label = positive && seconds <= labelSeconds ? 1 : 0
        }
        LogStore.shared.add("응답 \(response): \(store.samples[si].title), 전달 후 \(Int(seconds))초")

        if let ri = store.reminderIndex(rid) {
            if positive {
                store.reminders[ri].status = .done
                cancel(rid, kinds: [.failsafe, .explore])
            } else {
                requeue(ri)
            }
        }
        store.save()
    }

    /// "지금은 곤란해요"나 지움: 15분 뒤부터 다시 AI가 판단하고, 마감 안전장치를 다시 건다.
    private static func requeue(_ ri: Int) {
        let reminder = store.reminders[ri]
        guard reminder.deadline.timeIntervalSinceNow > 2 * 60 else {
            store.reminders[ri].status = .done
            return
        }
        store.reminders[ri].status = .waiting
        store.reminders[ri].explore = false
        store.reminders[ri].cooldownUntil = Date().addingTimeInterval(cooldown)
        schedule(store.reminders[ri], kind: .failsafe, at: reminder.deadline)
    }

    // MARK: - 깨어날 때마다

    /// 앱 열림, 화면 타이머, 알림 응답, 백그라운드 갱신 때 부른다.
    static func wake(reason: String, completion: (() -> Void)? = nil) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { wake(reason: reason, completion: completion) }
            return
        }
        guard !running else {
            completion?()
            return
        }
        running = true
        ContextCollector.shared.startAccelerometerRecording()

        syncDeliveries {
            if learningMode {
                topUpProbes()
            }
            finalizeLabels()
            collectMissingFeatures {
                learn()
                evaluate(reason: reason) {
                    store.save()
                    scheduleBackgroundRefresh()
                    running = false
                    completion?()
                }
            }
        }
    }

    /// 앱이 잠든 동안 나간 탐색·마감 알림을 찾아 샘플로 만든다.
    private static func syncDeliveries(then next: @escaping () -> Void) {
        let center = UNUserNotificationCenter.current()
        center.getPendingNotificationRequests { pending in
            center.getDeliveredNotifications { delivered in
                let pendingIDs = Set(pending.map(\.identifier))
                let deliveredDates = Dictionary(delivered.map { ($0.request.identifier, $0.date) },
                                                uniquingKeysWith: { first, _ in first })
                DispatchQueue.main.async {
                    let now = Date()
                    for reminder in store.reminders where reminder.status == .waiting {
                        let kind: DeliveryKind = reminder.explore ? .explore : .failsafe
                        let at = reminder.explore ? (reminder.exploreAt ?? reminder.deadline) : reminder.deadline
                        let id = notificationID(reminder.id, kind)
                        guard at <= now, !pendingIDs.contains(id) else { continue }
                        ensureSample(reminderId: reminder.id, kind: kind, deliveredAt: deliveredDates[id] ?? at)
                        LogStore.shared.add("\(kind.korean) 알림 전달 확인: \(reminder.title)")
                    }
                    for probe in store.probes where !probe.delivered && probe.at <= now {
                        let id = notificationID(probe.id, .probe)
                        guard !pendingIDs.contains(id) else { continue }
                        ensureSample(reminderId: probe.id, kind: .probe, deliveredAt: deliveredDates[id] ?? probe.at)
                    }
                    next()
                }
            }
        }
    }

    /// 전달 후 60초가 지나도 확인이 없으면 라벨 0으로 정한다 (나중에 탭해도 라벨은 그대로).
    private static func finalizeLabels() {
        let now = Date()
        for i in store.samples.indices where store.samples[i].label == nil
            && now.timeIntervalSince(store.samples[i].deliveredAt) > labelSeconds {
            store.samples[i].label = 0
        }
    }

    /// 탐색·마감 알림은 앱이 잠든 사이 나가므로, 전달 시점 센서 기록을 나중에 조회해 특징을 만든다.
    private static func collectMissingFeatures(then next: @escaping () -> Void) {
        let now = Date()
        let targets = store.samples.filter {
            let age = now.timeIntervalSince($0.deliveredAt)
            return $0.features == nil && age > sensorDelay && age < 3 * 24 * 60 * 60
        }
        guard !targets.isEmpty, ContextCollector.isAuthorized else {
            next()
            return
        }
        let group = DispatchGroup()
        for sample in targets {
            group.enter()
            ContextCollector.shared.collect(before: sample.deliveredAt) { snapshot in
                if let i = store.samples.firstIndex(where: { $0.id == sample.id }) {
                    let x = Features.vector(at: sample.deliveredAt, snapshot: snapshot)
                    store.samples[i].features = x
                    store.samples[i].p = store.samples[i].p ?? model.predict(x)
                }
                group.leave()
            }
        }
        group.notify(queue: .main) {
            LogStore.shared.add("전달 시점 센서 특징 \(targets.count)건 채움")
            next()
        }
    }

    /// 라벨과 특징이 모두 있는 샘플로 모델을 한 걸음씩 갱신한다.
    private static func learn() {
        for i in store.samples.indices where !store.samples[i].learned {
            guard let label = store.samples[i].label, let x = store.samples[i].features else { continue }
            let (before, after) = model.update(x, label: label)
            store.samples[i].learned = true
            store.samples[i].pBeforeUpdate = before
            store.samples[i].pAfterUpdate = after
            LogStore.shared.add(String(format: "학습: %@ 라벨 %d, 이 상황의 p %.2f → %.2f", store.samples[i].title, label, before, after))
        }
    }

    /// 기다리는 일정 중 마감이 가장 가까운 것 하나를 지금 보낼지 정한다.
    /// 앱을 보고 있을 때 p가 기준을 넘은 일정. 앱을 닫으면 1분 뒤 보낸다 (폰을 쓰고 있던 흐름이 이어지는 때).
    private struct DeferredDelivery {
        var reminderId: String
        var p: Double
        var theta: Double
        var features: [Double?]
        var at: Date
    }
    private static var deferred: DeferredDelivery?
    static let afterCloseDelay: TimeInterval = 60

    /// 마감 30분 전까지는 기준을 그대로 쓰고, 마지막 30분에만 0.75배로 조금 낮춘다.
    /// (12/3: 마감 2시간 전 기준이 0.19까지 내려가, 폰을 테이블에 둔 p 0.29 순간에 보낸 일이 있었다)
    static let lastMinutes: TimeInterval = 30 * 60

    private static func theta(for reminder: Reminder, at now: Date) -> Double {
        reminder.deadline.timeIntervalSince(now) > lastMinutes ? model.theta : model.theta * 0.75
    }

    /// 기다리는 일정을 마감 순으로 보고, 지금 p가 기준을 넘는 첫 일정을 보낸다.
    private static func evaluate(reason: String, then next: @escaping () -> Void) {
        let now = Date()
        let waiting = store.reminders.filter {
            $0.status == .waiting && !$0.explore && $0.windowStart <= now && now < $0.deadline
                && ($0.cooldownUntil ?? .distantPast) <= now
                && now.timeIntervalSince($0.createdAt) >= minDelayAfterAdd
        }.sorted { $0.deadline < $1.deadline }
        guard let first = waiting.first else {
            next()
            return
        }
        guard ContextCollector.isAuthorized else {
            LogStore.shared.add("모션 권한이 없어 AI 판단을 건너뜀 (마감 안전장치는 유지)")
            next()
            return
        }
        ContextCollector.shared.collect(before: now) { snapshot in
            let x = Features.vector(at: now, snapshot: snapshot, accelSeries: ContextCollector.shared.liveSeries())
            let p = model.predict(x)
            store.lastP = p
            store.lastEvaluated = now
            // 특징은 일정과 무관하므로 p는 하나, 기준 θ만 일정마다 다르다 (마감이 가까울수록 낮음)
            let passing = waiting.first { p >= theta(for: $0, at: now) }
            let target = passing ?? first
            let th = theta(for: target, at: now)
            // 앱 화면이 떠 있거나 전환 중이면 보내지 않는다
            let inApp = UIApplication.shared.applicationState != .background

            guard passing != nil else {
                store.decisions.append(DecisionRecord(time: now, title: target.title, p: p, theta: th,
                                                      delivered: false, note: reason))
                next()
                return
            }
            if inApp {
                if deferred?.reminderId != target.id {
                    store.decisions.append(DecisionRecord(time: now, title: target.title, p: p, theta: th, delivered: false,
                                                          note: "\(reason) · 앱 사용 중, 앱을 닫으면 1분 뒤 보냄"))
                }
                deferred = DeferredDelivery(reminderId: target.id, p: p, theta: th, features: x, at: now)
                next()
                return
            }
            deliverPolicy(target.id, p: p, theta: th, features: x, at: now, note: reason)
            next()
        }
    }

    private static func deliverPolicy(_ reminderId: String, p: Double, theta: Double, features: [Double?],
                                      at time: Date, note: String) {
        guard let ri = store.reminderIndex(reminderId), store.reminders[ri].status == .waiting else { return }
        let reminder = store.reminders[ri]
        cancel(reminderId, kinds: [.failsafe])
        schedule(reminder, kind: .policy, at: time.addingTimeInterval(1))
        store.reminders[ri].status = .delivered
        store.samples.append(Sample(reminderId: reminderId, title: reminder.title, kind: .policy,
                                    deliveredAt: time.addingTimeInterval(1), p: p, features: features))
        store.decisions.append(DecisionRecord(time: Date(), title: reminder.title, p: p, theta: theta,
                                              delivered: true, note: note))
        LogStore.shared.add(String(format: "AI 전달: %@ (p %.2f ≥ θ %.2f, %@)", reminder.title, p, theta, note))
        store.save()
    }

    /// 앱을 다시 열 때 부른다. 앱을 닫고 1분 뒤로 예약했는데 그 전에 다시 열었다면, 쓰는 중에 오지 않게 취소한다.
    static func appDidBecomeActive() {
        let now = Date()
        for i in store.samples.indices.reversed()
        where store.samples[i].kind == .policy && store.samples[i].deliveredAt > now && store.samples[i].response == nil {
            let rid = store.samples[i].reminderId
            cancel(rid, kinds: [.policy])
            store.samples.remove(at: i)
            if let ri = store.reminderIndex(rid), store.reminders[ri].status == .delivered {
                store.reminders[ri].status = .waiting
                schedule(store.reminders[ri], kind: .failsafe, at: store.reminders[ri].deadline)
                LogStore.shared.add("앱을 다시 열어 \(store.reminders[ri].title) 1분 뒤 전달을 취소")
            }
        }
        store.save()
    }

    /// 앱을 닫을 때 부른다. 앱을 보던 중 p가 높았던 일정이 있으면 1분 뒤로 예약한다.
    static func appDidEnterBackground() {
        guard let d = deferred else { return }
        deferred = nil
        // 5분 넘게 지난 판단은 쓰지 않는다
        guard Date().timeIntervalSince(d.at) < 5 * 60,
              let ri = store.reminderIndex(d.reminderId), store.reminders[ri].status == .waiting,
              store.reminders[ri].deadline > Date().addingTimeInterval(afterCloseDelay) else { return }
        let reminder = store.reminders[ri]
        let at = Date().addingTimeInterval(afterCloseDelay)
        cancel(d.reminderId, kinds: [.failsafe])
        schedule(reminder, kind: .policy, at: at)
        store.reminders[ri].status = .delivered
        store.samples.append(Sample(reminderId: d.reminderId, title: reminder.title, kind: .policy,
                                    deliveredAt: at, p: d.p, features: d.features))
        store.decisions.append(DecisionRecord(time: Date(), title: reminder.title, p: d.p, theta: d.theta,
                                              delivered: true, note: "앱을 닫고 1분 뒤 전달 예약"))
        LogStore.shared.add(String(format: "앱 닫힘: %@ 1분 뒤 전달 (앱 사용 중 p %.2f)", reminder.title, d.p))
        store.save()
    }

    // MARK: - 사용자 학습 모드

    static func setLearningMode(_ on: Bool) {
        UserDefaults.standard.set(on, forKey: learningModeKey)
        if on {
            LogStore.shared.add("사용자 학습 모드 켬: 하루 \(probesPerDay)번 학습 알림")
            topUpProbes()
        } else {
            let waiting = store.probes.filter { !$0.delivered }
            UNUserNotificationCenter.current().removePendingNotificationRequests(
                withIdentifiers: waiting.map { notificationID($0.id, .probe) })
            store.probes.removeAll { !$0.delivered }
            UserDefaults.standard.removeObject(forKey: plannedDaysKey)
            LogStore.shared.add("사용자 학습 모드 끔: 예약된 학습 알림 \(waiting.count)개 취소")
        }
        store.save()
    }

    private static let plannedDaysKey = "probePlannedDays"

    /// 오늘 남은 시간과 내일의 학습 알림을 하루에 한 번만 정한다. 오늘은 남은 시간에 비례해 줄인다.
    private static func topUpProbes() {
        let calendar = Calendar.current
        let now = Date()
        var planned = Set(UserDefaults.standard.stringArray(forKey: plannedDaysKey) ?? [])
        var added = 0
        for offset in 0...1 {
            guard let day = calendar.date(byAdding: .day, value: offset, to: calendar.startOfDay(for: now)),
                  let dayStart = calendar.date(bySettingHour: probeStartHour, minute: 0, second: 0, of: day),
                  let dayEnd = calendar.date(bySettingHour: probeEndHour, minute: 0, second: 0, of: day) else { continue }
            let parts = calendar.dateComponents([.year, .month, .day], from: day)
            let key = "\(parts.year ?? 0)-\(parts.month ?? 0)-\(parts.day ?? 0)"
            let from = max(dayStart, now.addingTimeInterval(10 * 60))
            guard !planned.contains(key), from < dayEnd else { continue }
            planned.insert(key)
            let fraction = dayEnd.timeIntervalSince(from) / dayEnd.timeIntervalSince(dayStart)
            let target = Int((Double(probesPerDay) * fraction).rounded(.up))
            let existing = store.probes.filter { $0.at >= from && $0.at <= dayEnd }
            var times = existing.map(\.at)
            var need = target - existing.count
            var candidates = stride(from: from.timeIntervalSince1970, to: dayEnd.timeIntervalSince1970, by: 60).shuffled()
            while need > 0, let t = candidates.popLast() {
                let date = Date(timeIntervalSince1970: t)
                guard times.allSatisfy({ abs($0.timeIntervalSince(date)) >= probeGap }) else { continue }
                let probe = Probe(at: date)
                store.probes.append(probe)
                times.append(date)
                scheduleProbe(probe)
                need -= 1
                added += 1
            }
        }
        UserDefaults.standard.set(Array(planned.sorted().suffix(30)), forKey: plannedDaysKey)
        if added > 0 {
            store.probes.sort { $0.at < $1.at }
            LogStore.shared.add("학습 알림 \(added)개 예약")
        }
    }

    private static func scheduleProbe(_ probe: Probe) {
        let content = UNMutableNotificationContent()
        content.title = "RightTime 학습 알림"
        content.body = "지금 알림을 보기 편한 때인지 배우는 중이에요. 확인했다면 눌러 주세요."
        content.sound = .default
        content.categoryIdentifier = categoryID
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: max(1, probe.at.timeIntervalSinceNow), repeats: false)
        let request = UNNotificationRequest(identifier: notificationID(probe.id, .probe), content: content, trigger: trigger)
        UNUserNotificationCenter.current().add(request) { error in
            if let error {
                LogStore.shared.add("학습 알림 예약 실패: \(error.localizedDescription)")
            }
        }
    }

    // MARK: - 백그라운드 갱신

    static func registerBackgroundTask() {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: refreshTaskID, using: nil) { task in
            guard let task = task as? BGAppRefreshTask else { return }
            task.expirationHandler = {
                task.setTaskCompleted(success: false)
            }
            wake(reason: "백그라운드 갱신") {
                task.setTaskCompleted(success: true)
            }
        }
    }

    private static func scheduleBackgroundRefresh() {
        let request = BGAppRefreshTaskRequest(identifier: refreshTaskID)
        request.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
        do {
            try BGTaskScheduler.shared.submit(request)
        } catch {
            LogStore.shared.add("백그라운드 갱신 예약 실패: \(error.localizedDescription)")
        }
    }
}
