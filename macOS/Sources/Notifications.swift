import SwiftUI
import UserNotifications

enum DeliveryMode:String,CaseIterable {
    case off, failures, all
    var title:String {
        switch self {
        case .off: return "Выключены"
        case .failures: return "Только ошибки"
        case .all: return "Все результаты"
        }
    }
}

struct JobEvent {
    let title:String
    let failed:Bool
    init(_ job:Job) {
        switch job.op {
        case "backup":title = "Создание копии"
        case "verify":title = "Проверка архива"
        case "restore":title = "Восстановление"
        case "upload":title = "Выгрузка в S3"
        case "copy":title = "Копирование в S3"
        default:title = "Задание ARCA"
        }
        failed = job.state == "error"
    }
}

struct JobObserver {
    private var seen = [String:Set<String>]()
    // При первом ответе запоминаем только завершённые задания. Активные отслеживаем до результата.
    mutating func receive(_ jobs:[Job],server:String,mode:DeliveryMode) -> [JobEvent] {
        let baseline = seen[server] == nil
        var known = seen[server] ?? []
        var events = [JobEvent]()
        for job in jobs where job.state == "done" || job.state == "error" {
            guard !job.id.isEmpty, known.insert(job.id).inserted, !baseline, mode != .off else { continue }
            if mode == .all || job.state == "error" { events.append(JobEvent(job)) }
        }
        seen[server] = known
        return events
    }

    static func message(_ batch:[JobEvent]) -> (String,String) {
        if batch.count == 1, let first = batch.first {
            return (first.title,first.failed ? "Задание завершилось ошибкой. Откройте журнал ARCA." : "Задание выполнено успешно.")
        }
        let failed = batch.filter(\.failed).count
        return ("Результаты заданий ARCA","Выполнено успешно  \(batch.count - failed)\nОшибок  \(failed)")
    }
}

final class ForegroundBanners:NSObject,UNUserNotificationCenterDelegate {
    func userNotificationCenter(_ center:UNUserNotificationCenter,willPresent notification:UNNotification,
                                withCompletionHandler completionHandler:@escaping (UNNotificationPresentationOptions)->Void) {
        completionHandler([.banner,.list])
    }
}

@MainActor final class Alerts:ObservableObject {
    @Published private(set) var mode:DeliveryMode = .off
    @Published private(set) var permission:UNAuthorizationStatus?
    @Published private(set) var banners = false
    @Published private(set) var error = ""
    @Published private(set) var busy = false
    @Published private(set) var probeSent = false
    private var observer = JobObserver()
    private var batch = [JobEvent]()
    private var flush:Task<Void,Never>?
    private var last = Date.distantPast
    private let delegate = ForegroundBanners()
    private let setting = "JobAlerts"
    private var center:UNUserNotificationCenter?

    // Системный центр создаём только в установленном приложении, без запроса разрешения при запуске.
    func start() {
        guard Bundle.main.bundleIdentifier == "local.arca.desktop" else { return }
        mode = DeliveryMode(rawValue:UserDefaults.standard.string(forKey:setting) ?? "") ?? .off
        if mode != .off { refresh() }
    }

    private func system() -> UNUserNotificationCenter {
        if let center { return center }
        let value = UNUserNotificationCenter.current()
        value.delegate = delegate
        center = value
        return value
    }
    func refresh() {
        guard Bundle.main.bundleIdentifier == "local.arca.desktop", !busy else { return }
        Task { await readSettings() }
    }
    private func readSettings() async {
        let settings = await system().notificationSettings()
        permission = settings.authorizationStatus
        banners = settings.alertSetting == .enabled
    }
    var permitted:Bool { permission == .authorized || permission == .provisional }
    var description:String {
        if permission == nil { return "Проверяем разрешение macOS" }
        if permission == .notDetermined { return "macOS ещё не запрашивала разрешение" }
        if !permitted { return "macOS запретила уведомления ARCA" }
        return banners ? "macOS разрешила уведомления" : "Разрешены уведомления без баннеров"
    }
    func select(_ new:DeliveryMode) {
        guard !busy else { return }
        error = ""
        probeSent = false
        flush?.cancel()
        flush = nil
        batch.removeAll()
        mode = new
        UserDefaults.standard.set(new.rawValue,forKey:setting)
        guard new != .off else { return }
        busy = true
        Task {
            defer { busy = false }
            await readSettings()
            if permission == .notDetermined {
                do { _ = try await system().requestAuthorization(options:[.alert]) }
                catch { self.error = "Разрешение недоступно. Проверьте настройки уведомлений macOS." }
                await readSettings()
            }
        }
    }
    var canTest:Bool { permitted && !busy && mode != .off }
    func test() {
        guard canTest, Bundle.main.bundleIdentifier == "local.arca.desktop" else { return }
        busy = true
        probeSent = false
        error = ""
        Task {
            defer { busy = false }
            await readSettings()
            guard permitted else { return }
            let content = UNMutableNotificationContent()
            content.title = "Пробное уведомление ARCA"
            content.body = "Проверка уведомлений. Задания на сервере не запускались."
            do {
                try await system().add(UNNotificationRequest(identifier:"arca.test",content:content,trigger:nil))
                probeSent = true
            } catch { self.error = "Не удалось передать уведомление macOS. Проверьте разрешение и настройки приложения." }
        }
    }

    func observe(_ jobs:[Job],server:String) {
        let events = observer.receive(jobs,server:server,mode:mode)
        guard !events.isEmpty else { return }
        batch += events
        guard flush == nil else { return }
        // Объединяем одновременные результаты разных серверов. Интервал между баннерами — от 30 секунд.
        let delay = max(3,30 - Date().timeIntervalSince(last))
        flush = Task {
            do { try await Task.sleep(nanoseconds:UInt64(min(delay,30) * 1_000_000_000)) }
            catch { return }
            await readSettings()
            guard !Task.isCancelled else { return }
            let events = batch
            batch.removeAll()
            flush = nil
            guard permitted, !events.isEmpty, mode != .off else { return }
            last = Date()
            let content = UNMutableNotificationContent()
            (content.title,content.body) = JobObserver.message(events)
            content.threadIdentifier = "arca.jobs"
            do { try await system().add(UNNotificationRequest(identifier:UUID().uuidString,content:content,trigger:nil)) }
            catch { self.error = "Не удалось показать уведомление. Проверьте разрешение macOS." }
        }
    }
}

struct NotificationSettings:View {
    @ObservedObject var alerts:Alerts
    @Environment(\.dismiss) var dismiss
    var body:some View {
        VStack(alignment:.leading,spacing:15) {
            Label("Уведомления macOS",systemImage:"bell").font(.title.bold())
            Text("Для всех серверов на этом Mac. ARCA сообщает о результате резервирования, проверки, восстановления и выгрузки в S3.")
            Picker("Показывать",selection:Binding(get:{ alerts.mode },set:{ alerts.select($0) })) {
                ForEach(DeliveryMode.allCases,id:\.rawValue) { Text($0.title).tag($0) }
            }.pickerStyle(.segmented).disabled(alerts.busy)
            Text(alerts.description).font(.headline)
            if alerts.permission == .denied || (alerts.permitted && !alerts.banners) {
                Text("Откройте «Системные настройки» → «Уведомления» → ARCA. Разрешите уведомления и выберите баннеры. Проверьте режим фокусирования.")
            }
            if alerts.mode != .off && alerts.permission == .notDetermined {
                Button("Запросить разрешение") { alerts.select(alerts.mode) }.disabled(alerts.busy)
            }
            Button("Пробное уведомление",systemImage:"bell.badge") { alerts.test() }
                .disabled(!alerts.canTest)
            if alerts.probeSent {
                Text("Передано macOS. Проверьте Центр уведомлений и режим фокусирования.").foregroundStyle(.secondary)
            }
            if !alerts.error.isEmpty { Text(alerts.error).foregroundStyle(.orange) }
            Text("После первого входа уведомления приходят и при закрытом окне. При выходе через ⌘Q опрос останавливается. Близкие результаты объединяются. Имена баз, адреса и тексты ошибок не показываются.").foregroundStyle(.secondary)
            HStack {
                Button("Проверить разрешение") { alerts.refresh() }.disabled(alerts.busy)
                Spacer()
                Button("Готово") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }.fixedSize(horizontal:false,vertical:true).padding(24).frame(width:530)
        .onAppear { alerts.refresh() }
    }
}
