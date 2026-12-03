import AppIntents
import UIKit

/// 단축어 개인 자동화에서 부르는 동작. 앱을 열지 않고 백그라운드에서 지금 상황으로 판단한다.
/// 예: "카카오톡을 열 때", "충전기를 뺄 때" 자동화에 이 동작을 넣으면, 폰을 쓰기 시작한 순간에 AI가 판단할 기회를 얻는다.
struct JudgeNowIntent: AppIntent {
    static var title: LocalizedStringResource = "RightTime 지금 판단"
    static var description = IntentDescription("지금 상황으로 기다리는 일정을 보낼지 AI가 판단합니다. 앱은 열리지 않습니다.")
    static var openAppWhenRun: Bool = false

    @Parameter(title: "계기", default: "단축어")
    var trigger: String

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        ContextCollector.shared.startLiveAccelerometer()
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            Planner.wake(reason: "단축어: \(trigger)") { done.resume() }
        }
        if UIApplication.shared.applicationState == .background {
            ContextCollector.shared.stopLiveAccelerometer()
        }
        let p = ReminderStore.shared.lastP.map { String(format: "%.0f%%", $0 * 100) } ?? "-"
        return .result(dialog: "RightTime 판단 완료 (처리할 수 있을 확률 \(p))")
    }
}

struct RightTimeShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: JudgeNowIntent(),
                    phrases: ["\(.applicationName) 지금 판단"],
                    shortTitle: "지금 판단",
                    systemImageName: "bell.badge")
    }
}
