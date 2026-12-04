import BackgroundTasks
import UIKit
import UserNotifications

/// 일정마다 알림 시점을 정하고, 응답이 올 때마다 모델을 바로 갱신한다.
///
/// 사용자는 일정 시각만 넣는다. 판단 기간은 전날 오전 8시(그 뒤에 넣으면 넣은 때)부터 일정 30분 전(deadline)까지.
/// - 일반 일정 (80%): 단축어 자동화·백그라운드 갱신·알림 버튼 응답으로 앱이 백그라운드에서 깨어날 때마다 지금 context로 확인 확률 p를 예측해 p ≥ θ면 바로 보낸다.
///   deadline 30분 전부터는 θ를 0.75배로 조금 낮추고, 끝까지 확인이 없으면 deadline에 마지막 알림(안전장치)이 나간다.
/// - 지움·5분 무응답이면 10분 쉬었다가 다시 판단한다. 하루 최대 3번, 밤 11시~아침 8시는 보내지 않는다 (마지막 알림은 예외).
/// - 탐색 일정 (20%): AI 판단 없이 기간 안 무작위 시각에 보낸다. AI가 고르지 않은 순간의 응답도
///   배워야 모델이 자기 판단에만 맞춰 치우치지 않는다.
enum Planner {
    static let refreshTaskID: String = {
        // 재서명 도구가 이 값을 바꿀 수 있으므로 Info.plist에 실제로 들어 있는 값을 쓴다
        let ids = Bundle.main.object(forInfoDictionaryKey: "BGTaskSchedulerPermittedIdentifiers") as? [String]
        return ids?.first ?? "com.gipum.righttime.refresh"
    }()
    static let exploreRate = 0.2
    /// 라벨은 "지금 처리할 수 있나"다. 이 시간 안에 확인(탭 또는 '확인' 버튼)이면 1, 아니면 0.
    /// 화면을 봤는지(60초 내 탭)는 화면이 켜진 순간이면 거의 늘 1이라 AI가 고를 게 없었다 (12/3 데이터).
    static let labelSeconds: TimeInterval = 5 * 60
    static let sensorDelay: TimeInterval = 5 * 60   // 센서 기록이 조회 가능해질 때까지 기다리는 시간
    static let cooldown: TimeInterval = 10 * 60
    static let maxPerDay = 3
    static let quietStartHour = 23
    static let quietEndHour = 8
    static let windowStartHour = 8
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
        // .foreground 옵션이 없는 동작은 앱을 화면에 띄우지 않고 백그라운드에서 처리된다
        let confirm = UNNotificationAction(identifier: confirmAction, title: "확인", options: [])
        let category = UNNotificationCategory(identifier: categoryID, actions: [confirm],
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
        let f = Date.FormatStyle().month().day().hour().minute()
        content.body = reminder.eventAt == nil
            ? "마감 \(reminder.deadline.formatted(date: .omitted, time: .shortened))까지 · 길게 눌러 '확인'을 누르면 앱이 열리지 않아요"
            : "일정 \(reminder.eventTime.formatted(f)) · 길게 눌러 '확인'을 누르면 앱이 열리지 않아요"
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

    /// 밤 11시~아침 8시: 마지막 알림 말고는 보내지 않는다
    static func isQuiet(_ date: Date) -> Bool {
        let h = Calendar.current.component(.hour, from: date)
        return h >= quietStartHour || h < quietEndHour
    }

    /// 일정 시각으로 판단 기간을 정한다: 전날 오전 8시(그보다 늦게 넣으면 넣은 때)부터 일정 30분 전까지
    static func window(for eventAt: Date, from now: Date = Date()) -> (start: Date, end: Date) {
        let calendar = Calendar.current
        let dayBefore = calendar.date(byAdding: .day, value: -1, to: calendar.startOfDay(for: eventAt)) ?? eventAt
        let morning = calendar.date(bySettingHour: windowStartHour, minute: 0, second: 0, of: dayBefore) ?? dayBefore
        return (max(morning, now), eventAt.addingTimeInterval(-lastMinutes))
    }

    /// 이 일정을 그날 이미 몇 번 보냈는지 (마지막 알림 제외)
    static func sentCount(_ reminderId: String, on day: Date) -> Int {
        store.samples.filter {
            $0.reminderId == reminderId && $0.kind != .failsafe && Calendar.current.isDate($0.deliveredAt, inSameDayAs: day)
        }.count
    }

    /// 지금 보낼 수 있는 시각인가: 조용한 시간이 아니고 그날 횟수가 남았는가
    private static func canSend(_ reminderId: String, at date: Date) -> Bool {
        !isQuiet(date) && sentCount(reminderId, on: date) < maxPerDay
    }

    /// from~to에서 조용한 시간을 피한 무작위 시각. 없으면 nil
    private static func randomSendable(from: Date, to: Date) -> Date? {
        guard from < to else { return nil }
        let slots = stride(from: from.timeIntervalSince1970, to: to.timeIntervalSince1970, by: 60)
            .map { Date(timeIntervalSince1970: $0) }
            .filter { !isQuiet($0) }
        return slots.randomElement()
    }

    static func add(title: String, eventAt: Date) {
        let now = Date()
        let w = window(for: eventAt, from: now)
        var reminder = Reminder(title: title, windowStart: w.start, deadline: w.end)
        reminder.eventAt = eventAt
        if Double.random(in: 0..<1) < exploreRate,
           let at = randomSendable(from: max(w.start, now.addingTimeInterval(minDelayAfterAdd)), to: w.end.addingTimeInterval(-60)) {
            reminder.explore = true
            reminder.exploreAt = at
            schedule(reminder, kind: .explore, at: at)
            LogStore.shared.add("일정 추가(탐색): \(title), \(at.formatted(date: .abbreviated, time: .shortened))에 첫 알림")
        } else {
            LogStore.shared.add("일정 추가: \(title), \(w.start.formatted(date: .abbreviated, time: .shortened))부터 AI가 시점 판단")
        }
        // 탐색 일정도 확인이 없으면 다시 판단하므로 마지막 알림은 늘 걸어 둔다
        schedule(reminder, kind: .failsafe, at: w.end)
        store.reminders.append(reminder)
        store.reminders.sort { $0.deadline < $1.deadline }
        store.save()
        wake(reason: "일정 추가", judge: false)
    }

    static func delete(_ reminderId: String) {
        let all: [DeliveryKind] = [.policy, .explore, .failsafe, .planned]
        cancel(reminderId, kinds: all)
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: all.map { notificationID(reminderId, $0) })
        store.reminders.removeAll { $0.id == reminderId }
        store.save()
    }

    static func markDone(_ reminderId: String) {
        guard let i = store.reminderIndex(reminderId) else { return }
        cancel(reminderId, kinds: [.policy, .explore, .failsafe, .planned])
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
        // 같은 알림이 이미 샘플로 있으면 그것을 쓴다 (응답이 늦게 와도 원래 샘플에 붙도록)
        if let si = store.samples.lastIndex(where: {
            $0.reminderId == reminderId && $0.kind == kind && abs($0.deliveredAt.timeIntervalSince(deliveredAt)) < 120
        }) {
            return si
        }
        // 아직 라벨이 없는 같은 종류 샘플 (AI 판단 알림처럼 미리 만든 것)
        if let si = store.samples.lastIndex(where: {
            $0.reminderId == reminderId && $0.kind == kind && $0.label == nil && $0.response == nil
        }) {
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
        // 확인 버튼이나 본문 탭이면 확인, 지우면 미확인 (본문 탭은 iOS가 앱을 반드시 연다)
        let tapped = action == UNNotificationDefaultActionIdentifier
        let positive = action == confirmAction || tapped
        let response: String
        switch action {
        case confirmAction: response = "확인"
        case UNNotificationDefaultActionIdentifier: response = "탭"
        case laterAction: response = "곤란"
        default: response = "지움"
        }
        store.samples[si].respondedAt = respondedAt
        store.samples[si].response = response
        LogStore.shared.add("응답 \(response): \(store.samples[si].title), 전달 후 \(Int(seconds))초")

        if tapped {
            store.confirmedTitle = store.samples[si].title
        }
        if store.samples[si].label == nil {
            store.samples[si].label = positive && seconds <= labelSeconds ? 1 : 0
        }
        finishReminder(rid, positive: positive)
        store.save()
    }

    private static func finishReminder(_ rid: String, positive: Bool) {
        guard let ri = store.reminderIndex(rid) else { return }
        if positive {
            // 전날 확인한 일정은 끝내지 않고, 당일 아침 8시부터 다시 판단한다 (당일 알림은 따로 간다)
            if let eventAt = store.reminders[ri].eventAt, Date() < Calendar.current.startOfDay(for: eventAt) {
                let morning = Calendar.current.date(bySettingHour: windowStartHour, minute: 0, second: 0, of: eventAt) ?? eventAt
                cancel(rid, kinds: [.explore, .planned])
                store.reminders[ri].status = .waiting
                store.reminders[ri].explore = false
                store.reminders[ri].windowStart = min(morning, store.reminders[ri].deadline)
                store.reminders[ri].cooldownUntil = nil
                store.reminders[ri].plannedAt = nil
                LogStore.shared.add("전날 확인: \(store.reminders[ri].title), 당일 \(morning.formatted(date: .abbreviated, time: .shortened))부터 다시 판단")
                return
            }
            store.reminders[ri].status = .done
            cancel(rid, kinds: [.failsafe, .explore, .planned])
        } else {
            requeue(ri)
        }
    }

    /// 알림을 탭해 앱이 열린 뒤 "지금 처리할 수 있나요?"에 답했을 때
    static func answerAsk(_ yes: Bool) {
        guard let id = store.askSampleId, let si = store.samples.firstIndex(where: { $0.id == id }) else {
            store.askSampleId = nil
            return
        }
        store.askSampleId = nil
        if store.samples[si].label == nil {
            store.samples[si].label = yes ? 1 : 0
        }
        store.samples[si].response = yes ? "탭 후 지금 할게요" : "탭 후 나중에"
        LogStore.shared.add("응답 \(store.samples[si].response ?? ""): \(store.samples[si].title)")
        finishReminder(store.samples[si].reminderId, positive: yes)
        store.save()
        wake(reason: "처리 여부 응답", judge: false)
    }

    /// 지움·5분 무응답: 10분 뒤부터 다시 AI가 판단하고, 마지막 알림을 다시 건다.
    private static func requeue(_ ri: Int) {
        let reminder = store.reminders[ri]
        guard reminder.deadline.timeIntervalSinceNow > 2 * 60 else {
            store.reminders[ri].status = .done
            cancel(reminder.id, kinds: [.explore, .planned, .policy])
            return
        }
        cancel(reminder.id, kinds: [.explore, .planned])
        store.reminders[ri].status = .waiting
        store.reminders[ri].explore = false
        store.reminders[ri].cooldownUntil = Date().addingTimeInterval(cooldown)
        store.reminders[ri].plannedAt = nil
        schedule(store.reminders[ri], kind: .failsafe, at: reminder.deadline)
    }

    // MARK: - 예비 시각 (계기가 없을 때)

    /// 지금까지 응답으로 본 시간대별 처리율 (앞뒤 1시간 포함, 0.5를 2건분 섞어 표본이 적을 때 치우치지 않게)
    static func hourlyRate() -> [Int: Double] {
        let calendar = Calendar.current
        let labeled = store.samples.compactMap { s -> (Int, Int)? in
            guard let label = s.label else { return nil }
            return (calendar.component(.hour, from: s.deliveredAt), label)
        }
        var rate: [Int: Double] = [:]
        for h in 0..<24 {
            let near = labeled.filter { abs($0.0 - h) <= 1 || abs($0.0 - h) == 23 }
            rate[h] = (Double(near.reduce(0) { $0 + $1.1 }) + 1) / (Double(near.count) + 2)
        }
        return rate
    }

    /// 단축어 같은 계기가 끝까지 안 오면 쓰도록, 기간 안에서 처리율이 가장 높은 시각에 예비 알림을 걸어 둔다.
    /// 그보다 먼저 AI가 좋은 순간을 찾으면 예비 알림은 취소된다.
    private static func planBackup(_ ri: Int) {
        let reminder = store.reminders[ri]
        let now = Date()
        let from = max(reminder.windowStart, now.addingTimeInterval(minDelayAfterAdd), reminder.cooldownUntil ?? .distantPast)
        let to = reminder.deadline.addingTimeInterval(-10 * 60)
        guard from < to else { return }
        let rate = hourlyRate()
        let calendar = Calendar.current
        var best: (Date, Double)?
        var t = from
        while t <= to {
            defer { t = t.addingTimeInterval(30 * 60) }
            guard canSend(reminder.id, at: t) else { continue }
            let score = rate[calendar.component(.hour, from: t)] ?? 0.5
            if best == nil || score > best!.1 { best = (t, score) }
        }
        guard let pick = best else { return }
        let (at, score) = pick
        store.reminders[ri].plannedAt = at
        schedule(reminder, kind: .planned, at: at)
        LogStore.shared.add(String(format: "예비 시각: %@ %@ (이 시간대 처리율 %.0f%%)", reminder.title,
                                   at.formatted(date: .omitted, time: .shortened), score * 100))
    }

    /// 예비 시각 알림은 v3.11에서 없앴다 (폰 상태를 안 보고 울리고, 여러 일정이 같은 시각에 몰렸다).
    /// 이전 버전이 아직 울리지 않은 예비 알림을 걸어 두었다면 취소한다. 이미 울린 것은 기록을 위해 그대로 둔다.
    private static func dropFutureBackups() {
        let now = Date()
        for i in store.reminders.indices {
            guard let at = store.reminders[i].plannedAt, at > now else { continue }
            cancel(store.reminders[i].id, kinds: [.planned])
            store.reminders[i].plannedAt = nil
        }
    }

    // MARK: - 깨어날 때마다

    /// 앱 열림, 화면 타이머, 알림 응답, 백그라운드 갱신 때 부른다.
    /// - Parameter judge: false면 정리·학습만 하고 보낼지 판단하지 않는다 (앱을 열었을 때, 일정을 넣었을 때).
    ///   RightTime을 켜는 건 일정을 넣을 때뿐이라, 그 순간은 "알림 보기 좋은 때"를 대표하지 않는다.
    static func wake(reason: String, judge: Bool = true, completion: (() -> Void)? = nil) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { wake(reason: reason, judge: judge, completion: completion) }
            return
        }
        guard !running else {
            completion?()
            return
        }
        running = true
        dropFutureBackups()
        ContextCollector.shared.startAccelerometerRecording()

        syncDeliveries {
            if learningMode {
                topUpProbes()
            }
            finalizeLabels()
            collectMissingFeatures {
                learn()
                let finish = {
                    store.save()
                    scheduleBackgroundRefresh()
                    running = false
                    completion?()
                }
                if judge {
                    evaluate(reason: reason, then: finish)
                } else {
                    finish()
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
                        if let plannedAt = reminder.plannedAt, plannedAt <= now,
                           !pendingIDs.contains(notificationID(reminder.id, .planned)) {
                            let id = notificationID(reminder.id, .planned)
                            ensureSample(reminderId: reminder.id, kind: .planned, deliveredAt: deliveredDates[id] ?? plannedAt)
                            LogStore.shared.add("예비 시각 알림 전달 확인: \(reminder.title)")
                            continue
                        }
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

    /// 전달 후 5분이 지나도 확인이 없으면 라벨 0으로 정한다.
    private static func finalizeLabels() {
        let now = Date()
        for i in store.samples.indices where store.samples[i].label == nil
            && store.samples[i].id != store.askSampleId
            && now.timeIntervalSince(store.samples[i].deliveredAt) > labelSeconds {
            store.samples[i].label = 0
            // 답이 없던 알림이면 10분 뒤 다시 판단하도록 돌려놓는다
            if store.samples[i].response == nil, let ri = store.reminderIndex(store.samples[i].reminderId),
               store.reminders[ri].status == .delivered {
                LogStore.shared.add("5분 무응답: \(store.samples[i].title), 10분 뒤 다시 판단")
                requeue(ri)
            }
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
    /// 마감 30분 전까지는 기준을 그대로 쓰고, 마지막 30분에만 0.75배로 조금 낮춘다.
    /// (12/3: 마감 2시간 전 기준이 0.19까지 내려가, 폰을 테이블에 둔 p 0.29 순간에 보낸 일이 있었다)
    static let lastMinutes: TimeInterval = 30 * 60

    private static func theta(for reminder: Reminder, at now: Date) -> Double {
        reminder.deadline.timeIntervalSince(now) > lastMinutes ? model.theta : model.theta * 0.75
    }

    /// AI 판단 전에 거르는 "볼 수 없는 순간". nil이면 통과.
    /// - 암호가 켜진 폰이 잠겨 있음 (Apple 문서상 잠근 뒤 10~40초 늦게 반영)
    /// - 폰이 평평하게 놓인 채 손떨림도 없음 (테이블 위)
    static func unseenReason() -> String? {
        if !UIApplication.shared.isProtectedDataAvailable { return "잠겨 있음" }
        if let r = ContextCollector.shared.restingCheck(), r.resting {
            return String(format: "놓여 있음 (기울기 %.2f, 흔들림 %.4f)", r.flat, r.jitter)
        }
        return nil
    }

    /// 실시간 가속도를 켜고 3초 이상 모일 때까지 기다린다 (놓임 감지용)
    static func withLiveMotion(_ next: @escaping () -> Void) {
        ContextCollector.shared.startLiveAccelerometer()
        let wait = max(0, 3.2 - ContextCollector.shared.liveSpan())
        DispatchQueue.main.asyncAfter(deadline: .now() + wait, execute: next)
    }

    /// 기다리는 일정을 마감 순으로 보고, 지금 p가 기준을 넘는 첫 일정을 보낸다.
    private static func evaluate(reason: String, then next: @escaping () -> Void) {
        let now = Date()
        let waiting = store.reminders.filter {
            $0.status == .waiting && !$0.explore && $0.windowStart <= now && now < $0.deadline
                && ($0.cooldownUntil ?? .distantPast) <= now
                && now.timeIntervalSince($0.createdAt) >= minDelayAfterAdd
                && canSend($0.id, at: now)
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
        withLiveMotion {
        let now = Date()
        ContextCollector.shared.collect(before: now) { snapshot in
            let x = Features.vector(at: now, snapshot: snapshot, accelSeries: ContextCollector.shared.liveSeries())
            let p = model.predict(x)
            store.lastP = p
            store.lastEvaluated = now
            // 특징은 일정과 무관하므로 p는 하나, 기준 θ만 일정마다 다르다 (마감이 가까울수록 낮음)
            let passing = waiting.first { p >= theta(for: $0, at: now) }
            let target = passing ?? first
            let th = theta(for: target, at: now)
            // 앱 화면이 떠 있거나 전환 중이면 보내지 않는다 (알림을 탭해 앱이 열린 경우 등)
            let inApp = UIApplication.shared.applicationState != .background
            guard !inApp else {
                next()
                return
            }

            if let unseen = unseenReason() {
                store.decisions.append(DecisionRecord(time: now, title: target.title, p: p, theta: th,
                                                      delivered: false, note: "\(reason) · \(unseen)라 보류"))
                LogStore.shared.add(String(format: "보류: %@ (p %.2f, %@)", target.title, p, unseen))
                next()
                return
            }
            guard passing != nil else {
                store.decisions.append(DecisionRecord(time: now, title: target.title, p: p, theta: th,
                                                      delivered: false, note: reason))
                next()
                return
            }
            deliverPolicy(target.id, p: p, theta: th, features: x, at: now, note: reason)
            next()
        }
        }
    }

    private static func deliverPolicy(_ reminderId: String, p: Double, theta: Double, features: [Double?],
                                      at time: Date, note: String) {
        guard let ri = store.reminderIndex(reminderId), store.reminders[ri].status == .waiting else { return }
        let reminder = store.reminders[ri]
        cancel(reminderId, kinds: [.planned])
        store.reminders[ri].plannedAt = nil
        schedule(reminder, kind: .policy, at: time.addingTimeInterval(1))
        store.reminders[ri].status = .delivered
        store.samples.append(Sample(reminderId: reminderId, title: reminder.title, kind: .policy,
                                    deliveredAt: time.addingTimeInterval(1), p: p, features: features))
        store.decisions.append(DecisionRecord(time: Date(), title: reminder.title, p: p, theta: theta,
                                              delivered: true, note: note))
        LogStore.shared.add(String(format: "AI 전달: %@ (p %.2f ≥ θ %.2f, %@)", reminder.title, p, theta, note))
        store.save()
    }

    /// AI 탭에서 지금 확률만 계산해 보여 준다. 보내지 않고 기록도 남기지 않는다.
    static func previewP() {
        guard ContextCollector.isAuthorized else { return }
        let now = Date()
        ContextCollector.shared.collect(before: now) { snapshot in
            let x = Features.vector(at: now, snapshot: snapshot, accelSeries: ContextCollector.shared.liveSeries())
            store.lastP = model.predict(x)
            store.lastEvaluated = now
        }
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
        content.body = "알림을 봤다면 탭하거나, 길게 눌러 '확인'을 눌러 주세요 ('확인'은 앱이 열리지 않아요)."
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
