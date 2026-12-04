import SwiftUI
import UserNotifications

extension Color {
    /// 앱 아이콘의 남색 (#4F5BD5)과 주황 (#FF9F43)
    static let brand = Color(red: 0x4F / 255, green: 0x5B / 255, blue: 0xD5 / 255)
    static let brandAccent = Color(red: 0xFF / 255, green: 0x9F / 255, blue: 0x43 / 255)
}

struct ContentView: View {
    @ObservedObject private var store = ReminderStore.shared

    var body: some View {
        TabView {
            CalendarView()
                .tabItem { Label("캘린더", systemImage: "calendar") }
            AIView()
                .tabItem { Label("AI", systemImage: "brain") }
            SettingsView()
                .tabItem { Label("설정·기록", systemImage: "gearshape") }
        }
        .tint(.brand)
        .alert("지금 이 일을 처리할 수 있나요?", isPresented: Binding(
            get: { store.askSampleId != nil },
            set: { _ in })) {  // 버튼이 답을 처리한다
            Button("예, 지금 할게요") { Planner.answerAsk(true) }
            Button("나중에", role: .cancel) { Planner.answerAsk(false) }
        } message: {
            Text(askTitle)
        }
    }

    private var askTitle: String {
        guard let id = store.askSampleId, let s = store.samples.first(where: { $0.id == id }) else { return "" }
        return "\(s.title) · 답에 따라 AI가 이런 순간을 배워요"
    }
}

// MARK: - 캘린더

extension Calendar {
    static let mondayFirst: Calendar = {
        var calendar = Calendar.current
        calendar.firstWeekday = 2
        return calendar
    }()

    func startOfMonth(_ date: Date) -> Date {
        self.date(from: dateComponents([.year, .month], from: date)) ?? date
    }
}

struct CalendarView: View {
    @AppStorage(Planner.learningModeKey) private var learningMode = false
    /// 이번 달을 0으로 한 달 번호. 페이지를 넘기면 바뀐다.
    @State private var page = 0
    @State private var path: [Date] = []
    @State private var showingAdd = false

    private let calendar = Calendar.mondayFirst
    private let pages = -12...24
    private let weekdays = ["월", "화", "수", "목", "금", "토", "일"]
    private let thisMonth = Calendar.mondayFirst.startOfMonth(Date())

    private func month(_ offset: Int) -> Date {
        calendar.date(byAdding: .month, value: offset, to: thisMonth) ?? thisMonth
    }

    var body: some View {
        NavigationStack(path: $path) {
            VStack(spacing: 0) {
                header
                weekdayRow
                Divider()
                // 손가락을 따라 옆 달이 이어서 밀려 들어오도록 페이지 넘김으로 보여 준다
                TabView(selection: $page) {
                    ForEach(pages, id: \.self) { offset in
                        MonthGrid(month: month(offset)) { day in path.append(day) }
                            .tag(offset)
                    }
                }
                .tabViewStyle(.page(indexDisplayMode: .never))
            }
            .toolbar(.hidden, for: .navigationBar)
            .navigationDestination(for: Date.self) { day in
                DayDetailView(day: day)
            }
            .sheet(isPresented: $showingAdd) {
                AddReminderView()
            }
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Text(monthTitle)
                .font(.title2.bold())
                .contentTransition(.numericText())
                .animation(.easeInOut, value: page)
            if learningMode {
                Text("학습 모드")
                    .font(.caption2.bold())
                    .padding(.horizontal, 6).padding(.vertical, 3)
                    .background(Capsule().fill(Color.brandAccent.opacity(0.2)))
                    .foregroundStyle(Color.brandAccent)
            }
            Spacer()
            Button { move(-1) } label: { Image(systemName: "chevron.left") }
                .disabled(page <= pages.lowerBound)
            Button("오늘") { withAnimation { page = 0 } }.font(.subheadline)
            Button { move(1) } label: { Image(systemName: "chevron.right") }
                .disabled(page >= pages.upperBound)
            Button { showingAdd = true } label: { Image(systemName: "plus.circle.fill").font(.title3) }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private var weekdayRow: some View {
        HStack(spacing: 0) {
            ForEach(Array(weekdays.enumerated()), id: \.offset) { index, name in
                Text(name)
                    .font(.caption)
                    .foregroundStyle(index == 6 ? Color.red : Color.secondary)
                    .frame(maxWidth: .infinity)
            }
        }
        .padding(.bottom, 6)
    }

    private var monthTitle: String {
        let parts = calendar.dateComponents([.year, .month], from: month(page))
        return "\(parts.year ?? 0)년 \(parts.month ?? 0)월"
    }

    private func move(_ months: Int) {
        let next = min(max(page + months, pages.lowerBound), pages.upperBound)
        withAnimation(.easeInOut(duration: 0.3)) { page = next }
    }
}

/// 한 달 칸. 월요일부터 시작하는 주 단위로, 앞뒤 달 날짜는 흐리게 보인다.
struct MonthGrid: View {
    let month: Date
    let onTap: (Date) -> Void
    @ObservedObject private var store = ReminderStore.shared
    private let calendar = Calendar.mondayFirst

    var body: some View {
        GeometryReader { geo in
            let days = gridDays
            let rows = days.count / 7
            let height = geo.size.height / CGFloat(max(rows, 1))
            VStack(spacing: 0) {
                ForEach(0..<rows, id: \.self) { row in
                    HStack(spacing: 0) {
                        ForEach(0..<7, id: \.self) { column in
                            let day = days[row * 7 + column]
                            DayCell(day: day,
                                    inMonth: calendar.isDate(day, equalTo: month, toGranularity: .month),
                                    isSunday: column == 6,
                                    items: reminders(on: day))
                                .frame(maxWidth: .infinity)
                                .frame(height: height)
                                .contentShape(Rectangle())
                                .onTapGesture { onTap(day) }
                        }
                    }
                    Divider()
                }
            }
        }
        .background(Color(.systemBackground))
    }

    private var gridDays: [Date] {
        guard let range = calendar.range(of: .day, in: .month, for: month) else { return [] }
        let leading = (calendar.component(.weekday, from: month) + 5) % 7
        let weeks = Int(ceil(Double(leading + range.count) / 7))
        guard let first = calendar.date(byAdding: .day, value: -leading, to: month) else { return [] }
        return (0..<(weeks * 7)).compactMap { calendar.date(byAdding: .day, value: $0, to: first) }
    }

    private func reminders(on day: Date) -> [Reminder] {
        store.reminders
            .filter { calendar.isDate($0.eventTime, inSameDayAs: day) }
            .sorted { $0.eventTime < $1.eventTime }
    }
}

struct DayCell: View {
    let day: Date
    let inMonth: Bool
    let isSunday: Bool
    let items: [Reminder]

    private var isToday: Bool { Calendar.current.isDateInToday(day) }

    var body: some View {
        VStack(spacing: 3) {
            Text("\(Calendar.current.component(.day, from: day))")
                .font(.subheadline)
                .foregroundStyle(isToday ? Color.white : (isSunday ? Color.red : Color.primary))
                .frame(width: 26, height: 26)
                .background {
                    if isToday { Circle().fill(Color.accentColor) }
                }
            ForEach(items.prefix(3)) { item in
                Text(item.title)
                    .font(.system(size: 10, weight: .medium))
                    .lineLimit(1)
                    .padding(.horizontal, 3)
                    .padding(.vertical, 2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 4).fill(chipColor(item)))
                    .foregroundStyle(.white)
            }
            if items.count > 3 {
                Text("+\(items.count - 3)").font(.system(size: 9)).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(.top, 4)
        .padding(.horizontal, 2)
        .opacity(inMonth ? 1 : 0.35)
    }

    private func chipColor(_ item: Reminder) -> Color {
        switch item.status {
        case .waiting: return .brand
        case .delivered: return .brandAccent
        case .done: return .gray
        }
    }
}

struct DayDetailView: View {
    let day: Date
    @ObservedObject private var store = ReminderStore.shared
    @State private var showingAdd = false

    private var items: [Reminder] {
        store.reminders
            .filter { Calendar.current.isDate($0.eventTime, inSameDayAs: day) }
            .sorted { $0.eventTime < $1.eventTime }
    }

    var body: some View {
        List {
            if items.isEmpty {
                Section {
                    VStack(spacing: 12) {
                        Image("EmptyDay")
                            .resizable()
                            .scaledToFit()
                            .frame(maxWidth: 220)
                        Text("이날 일정이 없어요. 오른쪽 위 +로 일정 시각만 넣으면, 전날부터 AI가 확인하기 좋은 때를 골라 알려 줘요.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                }
            } else {
                Section {
                    ForEach(items) { ReminderRow(reminder: $0) }
                        .onDelete { offsets in
                            offsets.map { items[$0].id }.forEach(Planner.delete)
                        }
                } header: {
                    Text("할 일 \(items.count)개")
                } footer: {
                    Text("오른쪽으로 밀면 완료, 왼쪽으로 밀면 삭제돼요. 파란색은 AI가 시점을 고르는 중, 주황색은 알림을 보낸 것, 회색은 끝난 일정이에요.")
                }
            }
        }
        .navigationTitle(day.formatted(.dateTime.month().day().weekday(.wide)))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            Button { showingAdd = true } label: { Image(systemName: "plus") }
        }
        .sheet(isPresented: $showingAdd) {
            AddReminderView(day: day)
        }
    }
}

struct ReminderRow: View {
    let reminder: Reminder
    @ObservedObject private var store = ReminderStore.shared

    private var lastSample: Sample? {
        store.samples.last { $0.reminderId == reminder.id }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(reminder.title).font(.headline)
                Spacer()
                Text(statusText).font(.caption).foregroundStyle(statusColor)
            }
            Text(reminder.eventAt == nil
                 ? "\(reminder.windowStart.formatted(date: .omitted, time: .shortened)) ~ \(reminder.deadline.formatted(date: .omitted, time: .shortened)) 사이"
                 : "일정 \(reminder.eventTime.formatted(date: .omitted, time: .shortened)) · 알림 \(store.samples.filter { $0.reminderId == reminder.id }.count)번")
                .font(.caption).foregroundStyle(.secondary)
            if let sample = lastSample {
                Text(sampleText(sample)).font(.caption2).foregroundStyle(.secondary)
            }
        }
        .swipeActions(edge: .leading) {
            if reminder.status != .done {
                Button("완료") { Planner.markDone(reminder.id) }.tint(.green)
            }
        }
    }

    private var statusText: String {
        switch reminder.status {
        case .waiting:
            if reminder.explore { return "탐색 예약" }
            let confirmedBefore = reminder.eventAt != nil && store.samples.contains {
                $0.reminderId == reminder.id && $0.label == 1
            }
            return confirmedBefore ? "전날 확인 · 당일 대기" : "AI 대기"
        case .delivered: return "알림 보냄"
        case .done: return "끝남"
        }
    }

    private var statusColor: Color {
        switch reminder.status {
        case .waiting: return .blue
        case .delivered: return .orange
        case .done: return .secondary
        }
    }

    private func sampleText(_ s: Sample) -> String {
        var text = "\(s.kind.korean) 전달 \(s.deliveredAt.formatted(date: .omitted, time: .shortened))"
        if let p = s.p { text += String(format: " · p %.2f", p) }
        if let r = s.response { text += " · \(r)" }
        if let label = s.label { text += label == 1 ? " · 처리 가능" : " · 처리 못 함" }
        return text
    }
}

struct AddReminderView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var title = ""
    @State private var eventAt: Date
    @State private var now = Date()
    @State private var confirmUntitled = false

    static let untitled = "이름 없는 알림"

    /// day를 주면 그날 일정으로 시작한다 (오늘이면 3시간 뒤 정각, 다른 날은 오후 6시).
    init(day: Date? = nil) {
        let calendar = Calendar.current
        let now = Date()
        let later = now.addingTimeInterval(3 * 60 * 60)
        var start = calendar.date(bySetting: .minute, value: 0, of: later) ?? later
        if let day, !calendar.isDateInToday(day), day > now,
           let evening = calendar.date(bySettingHour: 18, minute: 0, second: 0, of: day) {
            start = evening
        }
        _eventAt = State(initialValue: start)
    }

    private var trimmedTitle: String { title.trimmingCharacters(in: .whitespaces) }

    /// 추가할 수 없는 이유. nil이면 추가할 수 있다.
    private var problem: String? {
        if eventAt <= now.addingTimeInterval(Planner.lastMinutes + 2 * 60) {
            return "일정은 지금부터 32분 뒤 이후로 정해 주세요. 알림은 일정 30분 전까지 보내요."
        }
        return nil
    }

    private var plan: String {
        let w = Planner.window(for: eventAt, from: now)
        let f = Date.FormatStyle().month().day().hour().minute()
        return "\(w.start.formatted(f))부터 \(w.end.formatted(f))까지 AI가 확인하기 좋은 때를 골라 알려요. 확인이 없으면 10분 쉬고 다시 판단하고(하루 최대 3번, 밤 11시~아침 8시 제외), 끝까지 확인이 없으면 \(w.end.formatted(f))에 마지막으로 알려요. 전날 확인해도 당일에 다시 알려요."
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("할 일 (예: 과제 제출, 약 먹기)", text: $title)
                } footer: {
                    if trimmedTitle.isEmpty {
                        Text("비워 두고 추가하면 '\(Self.untitled)'으로 추가할지 물어봐요.")
                    }
                }
                Section {
                    DatePicker("일정 시각", selection: $eventAt, displayedComponents: [.date, .hourAndMinute])
                } footer: {
                    Text(plan)
                }
                if let problem {
                    Section {
                        Label(problem, systemImage: "exclamationmark.circle")
                            .foregroundStyle(.red)
                            .font(.subheadline)
                    }
                }
            }
            .navigationTitle("일정 추가")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("취소") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("추가") {
                        if trimmedTitle.isEmpty {
                            confirmUntitled = true
                        } else {
                            save(trimmedTitle)
                        }
                    }
                    .disabled(problem != nil)
                }
            }
            .onReceive(Timer.publish(every: 15, on: .main, in: .common).autoconnect()) { now = $0 }
            .alert("알림 이름이 작성되지 않았습니다. 적용하시겠습니까?", isPresented: $confirmUntitled) {
                Button("예") { save(Self.untitled) }
                Button("아니오", role: .cancel) {}
            } message: {
                Text("'예'를 누르면 '\(Self.untitled)'으로 추가돼요.")
            }
        }
    }

    private func save(_ name: String) {
        Planner.add(title: name, eventAt: eventAt)
        dismiss()
    }
}

// MARK: - AI

struct AIView: View {
    @ObservedObject private var model = OnlineModel.shared
    @ObservedObject private var store = ReminderStore.shared
    @State private var confirmReset = false
    @AppStorage(Planner.learningModeKey) private var learningMode = false

    private var upcomingProbes: Int {
        store.probes.filter { !$0.delivered && $0.at > Date() }.count
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Image("LearningMode")
                        .resizable()
                        .scaledToFit()
                        .frame(maxWidth: .infinity)
                        .frame(height: 90)
                        .opacity(learningMode ? 1 : 0.4)
                    Toggle("사용자 학습 모드", isOn: Binding(
                        get: { learningMode },
                        set: { on in
                            learningMode = on
                            Planner.setLearningMode(on)
                        }))
                    if learningMode {
                        LabeledContent("예약된 학습 알림", value: "\(upcomingProbes)개")
                    }
                } footer: {
                    Text(learningMode
                         ? "하루 \(Planner.probesPerDay)번(\(Planner.probeStartHour)~\(Planner.probeEndHour)시) 무작위 시각에 학습 알림을 보내 응답을 더 모읍니다. 데이터가 빨리 쌓여 더 빨리 내게 맞춰집니다."
                         : "꺼 두면 직접 넣은 일정 알림만 보내고, 그 응답으로만 학습합니다. 켜면 무작위 학습 알림을 더 보내 더 빨리 개인화합니다.")
                }

                DemoSection()

                Section {
                    LabeledContent("지금 처리할 수 있을 확률 p", value: store.lastP.map { String(format: "%.2f", $0) } ?? "-")
                    LabeledContent("기준 θ (마감 30분 전부터 0.75배)", value: String(format: "%.2f", model.theta))
                    if let t = store.lastEvaluated {
                        LabeledContent("마지막 판단", value: t.formatted(date: .omitted, time: .standard))
                    }
                    Button("지금 확률 계산해 보기") { Planner.previewP() }
                } header: {
                    Text("현재 판단")
                } footer: {
                    Text("알림을 보낼지는 앱이 꺼져 있을 때만 판단해요: 단축어 자동화(다른 앱을 열 때, 충전기를 뺄 때), iOS 백그라운드 갱신, 알림 버튼 응답. 앱을 켜 둔 동안에는 확률만 보여 주고 보내지 않아요.")
                }

                Section {
                    LabeledContent("응답으로 학습한 횟수", value: "\(model.state.updates)회")
                    LabeledContent("응답 결과", value: store.accuracySummary)
                    LabeledContent("시작 모델", value: model.initial.trainedOn.isEmpty ? "-" : model.initial.trainedOn)
                } header: {
                    Text("실시간 학습")
                } footer: {
                    Text("알림에서 5분 안에 '지금 할게요'를 누르면 1, '지금은 곤란해요'·무반응이면 0으로 그 순간을 바로 학습합니다. 화면을 봤는지가 아니라 지금 처리할 수 있었는지를 배워요. 일정의 20%는 AI 판단 없이 무작위 시각에 보내 AI가 고르지 않은 상황도 배웁니다.")
                }

                Section("시작 대비 가장 많이 바뀐 가중치") {
                    ForEach(model.biggestChanges(5)) { change in
                        LabeledContent(change.name, value: String(format: "%+.2f → %+.2f", change.initial, change.now))
                    }
                }

                Section("최근 학습") {
                    let learned = store.samples.filter(\.learned).suffix(15).reversed()
                    if learned.isEmpty {
                        Text("아직 학습한 응답이 없습니다.").foregroundStyle(.secondary)
                    }
                    ForEach(Array(learned)) { s in
                        VStack(alignment: .leading) {
                            Text("\(s.title) · \(s.kind.korean) · 라벨 \(s.label ?? -1)")
                            Text(String(format: "이 상황의 p %.2f → %.2f", s.pBeforeUpdate ?? 0, s.pAfterUpdate ?? 0))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }

                Section("판단 기록") {
                    ForEach(Array(store.decisions.suffix(20).reversed())) { d in
                        HStack {
                            VStack(alignment: .leading) {
                                Text(d.title)
                                Text("\(d.time.formatted(date: .omitted, time: .shortened)) · \(d.note)")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Text(String(format: "p %.2f / θ %.2f", d.p, d.theta)).font(.caption.monospacedDigit())
                            Image(systemName: d.delivered ? "bell.fill" : "pause.circle")
                                .foregroundStyle(d.delivered ? .orange : .secondary)
                        }
                    }
                }

                Section {
                    Button("학습 초기화", role: .destructive) { confirmReset = true }
                }
            }
            .navigationTitle("AI")
            .confirmationDialog("기기에서 학습한 가중치를 시작 모델로 되돌릴까요?", isPresented: $confirmReset, titleVisibility: .visible) {
                Button("되돌리기", role: .destructive) { model.reset() }
            }
        }
    }
}

// MARK: - 발표 시연

struct DemoSection: View {
    @ObservedObject private var demo = DemoRunner.shared

    var body: some View {
        Section {
            Button {
                if demo.watching { demo.stopWatch("멈췄어요") } else { demo.startWatch() }
            } label: {
                if demo.watching {
                    Label("지켜보는 중 · \(demo.watchRemaining)초 남음 (누르면 멈춤)", systemImage: "eye")
                } else {
                    Label("들어 올리면 알림 시연 시작", systemImage: "hand.raised.fill")
                }
            }
            .disabled(demo.running)
            if demo.watching || !demo.watchState.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text(demo.watchState).font(.subheadline)
                    if let p = demo.watchP {
                        Text(String(format: "마지막 판단 p %.0f%% / 기준 %.0f%%", p * 100, OnlineModel.shared.theta * 100))
                            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    }
                }
            }

            Button {
                demo.startLive()
            } label: {
                if demo.running {
                    Label("\(demo.remaining)초 뒤 판단해요. 폰을 내려놓거나 들고 걸어 보세요", systemImage: "timer")
                } else {
                    Label("20초 뒤 지금 상황으로 판단하기", systemImage: "play.circle.fill")
                }
            }
            .disabled(demo.running || demo.watching)

            ForEach(DemoScenario.all) { scenario in
                Button {
                    demo.runScenario(scenario)
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(scenario.name)
                        Text(scenario.detail).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }

            if let r = demo.last {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Image(systemName: r.send ? "bell.badge.fill" : "pause.circle.fill")
                            .foregroundStyle(r.send ? Color.brandAccent : Color.secondary)
                        Text(r.send ? "보냄: 지금이 좋은 때" : "보류: 지금은 보내지 않음").font(.headline)
                    }
                    Text(r.title).font(.subheadline)
                    Text(String(format: "처리할 수 있을 확률 %.0f%% %@ 기준 %.0f%%", r.p * 100, r.send ? "≥" : "<", r.theta * 100))
                        .font(.subheadline.monospacedDigit())
                    if !r.up.isEmpty {
                        Text("올린 이유: " + r.up.joined(separator: ", ")).font(.caption).foregroundStyle(.secondary)
                    }
                    if !r.down.isEmpty {
                        Text("내린 이유: " + r.down.joined(separator: ", ")).font(.caption).foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 4)
            }
        } header: {
            Text("발표 시연")
        } footer: {
            Text("들어 올림 시연: 시작을 누르고 폰을 테이블에 내려놓으면, 놓여 있는 동안은 울리지 않다가 들어 올리는 순간 AI가 판단해 알림을 보내요. 화면은 켜 둔 채로 두세요. 상황을 누르면 5초 뒤 결과가 알림으로 와요. 그 사이 화면을 잠그면 잠금 화면에서 보여 줄 수 있어요. 시연 결과는 학습에 쓰지 않아요.")
        }
    }
}

// MARK: - 설정·기록

struct SettingsView: View {
    @ObservedObject private var log = LogStore.shared
    @State private var notificationStatus = "확인 중"

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack(spacing: 14) {
                        Image("LogoMark")
                            .resizable()
                            .scaledToFit()
                            .frame(width: 56, height: 56)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("RightTime").font(.title3.bold())
                            Text("알림 보기 좋은 때를 기기 안 AI가 골라 줘요")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Text("버전 \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "-")")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 4)
                }
                Section("권한") {
                    LabeledContent("알림", value: notificationStatus)
                    LabeledContent("모션", value: ContextCollector.isAuthorized ? "허용됨" : "허용 안 됨")
                    Button("알림 권한 요청") {
                        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { granted, _ in
                            LogStore.shared.add("알림 권한: \(granted ? "허용" : "거부")")
                            refreshStatus()
                        }
                    }
                    Button("모션 권한 요청") { ContextCollector.shared.requestMotionPermission() }
                }
                Section {
                    ShareLink("일정·학습 기록 내보내기 (JSON)", item: ReminderStore.fileURL)
                } footer: {
                    Text("파일 공유(iTunes)로도 righttime-v2.json, righttime-model.json, righttime-log.txt를 꺼낼 수 있습니다.")
                }
                Section("기록") {
                    Button("기록 지우기", role: .destructive) { log.clear() }
                    ForEach(Array(log.lines.prefix(150).enumerated()), id: \.offset) { _, line in
                        Text(line).font(.caption.monospaced())
                    }
                }
            }
            .navigationTitle("설정·기록")
            .onAppear(perform: refreshStatus)
        }
    }

    private func refreshStatus() {
        UNUserNotificationCenter.current().getNotificationSettings { settings in
            let text: String
            switch settings.authorizationStatus {
            case .authorized: text = "허용됨"
            case .denied: text = "거부됨"
            case .notDetermined: text = "아직 묻지 않음"
            case .provisional, .ephemeral: text = "임시 허용"
            @unknown default: text = "알 수 없음"
            }
            DispatchQueue.main.async { notificationStatus = text }
        }
    }
}
