import SwiftUI
import LocalAuthentication

enum LockDelay: Int, CaseIterable {
    case one = 1, five = 5, fifteen = 15, immediate = 0
    var title: String {
        switch self {
        case .immediate: return "Сразу при уходе из ARCA"
        case .one: return "Через 1 минуту бездействия"
        case .five: return "Через 5 минут бездействия"
        case .fifteen: return "Через 15 минут бездействия"
        }
    }
}

@MainActor
final class Store: ObservableObject {
    struct Server {
        var snapshot: Snapshot?
        var time: Date?
        var error: String?
        var loading = false
        var keyChanged = false
        var needsLogin = false
        var retry: Date?
        var receipt: Receipt?
        var recovered: String?
        var recent = [String:Receipt]()
        var status: String {
            if keyChanged { return "Ключ изменён" }
            if needsLogin { return "Нужен вход" }
            if loading && !online { return "Подключение" }
            if error != nil { return "Нет связи" }
            return online ? "На связи" : "Ожидание"
        }
        var saved: URL?
        var savedID: String?
        var failedDownloads = Set<String>()
        var online: Bool { snapshot != nil && error == nil }
    }

    struct Page:Hashable {
        let area:Area
        let server,db:String
    }
    struct Visit {
        let page:Page
        let archive:String
        let tab:Int
        let search:String
        let errorsOnly:Bool
    }
    var page:Page { Page(area:area,server:selected,db:database) }
    @Published private(set) var history = [Visit]()
    @Published private(set) var tab = 0
    private func remember() {
        history.append(Visit(page:page, archive:archive?.id ?? "", tab:tab,
                             search:journalID, errorsOnly:journalErrors))
        if history.count > 60 { history.removeFirst() }
    }
    @Published var journalID = ""
    @Published var journalErrors = false

    // Запоминаем выбор вместе с сервером и полным именем базы, включая контейнер.
    private func restoreView(_ visit: Visit) {
        guard page == visit.page, area == .database, !database.isEmpty else { return }
        tab = visit.tab
        journalID = visit.search
        journalErrors = visit.errorsOnly
        if copies.contains(where: { $0.id == visit.archive }) { selectedID = visit.archive }
    }
    func changeTab(_ value:Int,jobID:String = "") {
        guard value != tab else { return }
        remember()
        journalID = jobID
        journalErrors = false
        tab = value
    }
    func visit(_ target:Area,server id:String? = nil,db:String = "") {
        guard allowAction() else { return }
        if target == area && (id == nil || id == selected) && (db.isEmpty || db == database) {
            if target == .database { changeTab(0) }
            return
        }
        remember()
        if let id { select(id,db:db) }
        tab = 0
        area = target
        if target == .database, let previous = history.last(where: { $0.page == page }) {
            restoreView(previous)
        }
    }
    @Published var inspection = 0
    func openArchive(_ id:String) {
        guard !locked, copies.contains(where:{ $0.id == id }) else { return }
        if tab != 0 || archive?.id != id { remember() }
        tab = 0
        selectedID = id
        inspection += 1
    }
    func back() {
        guard allowAction() else { return }
        while let last = history.popLast() {
            guard profiles.contains(where:{ $0.id == last.page.server }) else { continue }
            select(last.page.server,db:last.page.db)
            area = last.page.area
            tab = 0
            restoreView(last)
            return
        }
    }
    @Published var area: Area = .database
    @Published var profiles = [Profile]()
    @Published var states = [String:Server]()
    @Published var selected = ""
    @Published var database = ""
    @Published var selectedID = ""
    @Published var notice = ""
    let alerts = Alerts()
    @Published var locked = false
    @Published var protected = false
    @Published private(set) var lockDelay: LockDelay = .immediate
    private var lockDeadline: ContinuousClock.Instant?
    private var lockTask: Task<Void, Never>?
    private weak var activePanel: NSSavePanel?
    private var sessionStarted = false
    var backgroundAllowed: Bool { !locked || sessionStarted }
    @Published var missing = [String:String]()
    struct Focus:Equatable {
        let profile:Profile?
        let db:String
    }
    var focus:Focus { Focus(profile:profile,db:database) }
    func available(_ original:Focus?) -> Bool {
        original == focus && !database.isEmpty && info?.databases?.contains(database) == true
    }
    // Никогда не заменяем исчезнувшую базу первой в ответе, даже если имя совпадает.
    func applySnapshot(_ result:Snapshot,to p:Profile) {
        alerts.observe(result.jobs ?? [],server:Mirror.key(p))
        let old = states[p.id]?.snapshot
        states[p.id,default:Server()].snapshot = result
        let previous = selected == p.id ? database : lastDatabase[p.id] ?? ""
        if !previous.isEmpty && result.databases?.contains(previous) != true {
            missing[p.id] = p.name + "  ›  " + (old?.path(previous) ?? previous)
            lastDatabase[p.id] = nil
            if selected == p.id { database = ""; selectedID = "" }
        } else if selected == p.id && database.isEmpty && missing[p.id] == nil {
            select(p.id)
        }
    }
    private var lastDatabase = [String:String]()
    private var started = false
    private var polling: Task<Void, Never>?
    private(set) var external = false
    let directory: URL
    @Published var downloads = [BackupDownload]()
    @Published var savingRequest:String?
    @Published var mirrors = [Mirror]()
    @Published var transferring = ""
    @Published var mirrorFailures = [String:String]()
    var nextAttempt = [String:Date]()
    var transfer: Task<Void,Never>?
    typealias Transport = @Sendable (Profile,Data,Bool) throws -> Data
    let transport: Transport
    private var challenge: LAContext?
    private var challengeID: UUID?
    init(directory: URL = URL.applicationSupportDirectory.appendingPathComponent("ARCA"),
         transport: @escaping Transport = { try SSH.call($0,input:$1,interactive:$2) }) {
        self.directory = directory
        self.transport = transport
    }
    private var file: URL { directory.appendingPathComponent("profiles.json") }
    var profile: Profile? { profiles.first { $0.id == selected } }
    var server: Server { states[selected] ?? Server() }
    var info: Snapshot? { server.snapshot }
    var copies: [Archive] { info?.archivesFor(database) ?? [] }
    var displayPath: String {
        [profile?.name, info?.container(database), plainDB(database)].compactMap { $0 }.joined(separator:"   ›   ")
    }
    var activeRule: StorageRule? { info?.effective("db:" + database) }
    var canUpload: Bool { activeRule?.ids.isEmpty == false }
    private var selectionFile: URL { directory.appendingPathComponent("selection.json") }
    var archive: Archive? { copies.first { $0.id == selectedID } ?? copies.first }
    // Подсветка и VoiceOver используют одну выбранную копию, даже пока ID задания ещё неизвестен.
    func isSelected(_ item:Archive) -> Bool { archive?.id == item.id }
    var jobs: [Job] { (info?.jobs ?? []).filter { $0.db == database } }
    // Прошлые успешные записи без запроса этой сессии остаются только в журнале.
    var lastAction: Job? {
        guard server.online, !locked, server.receipt?.db != database,
              let receipt = server.recent[database] else { return nil }
        // Агент добавляет новые задания в начало списка, даже в пределах одной секунды.
        guard let job = jobs.first, job.requestId == receipt.id, job.op == receipt.op else { return nil }
        if !job.active, job.state == "done" {
            // После ротации выбранной становится соседняя копия. Успех ей не принадлежит.
            guard let id = job.archive, !id.isEmpty, archive?.id == id else { return nil }
        } else if tab == 0, !job.active, let id = job.archive, !id.isEmpty,
                  copies.contains(where:{ $0.id == id }), archive?.id != id { return nil }
        return job
    }
    var serverAction:Job? {
        guard server.online, !locked, server.receipt?.db != database else { return nil }
        if let latest = jobs.first, latest.state == "error" { return latest }
        return jobs.first(where:\.active)
    }
    var schedule: Schedule? { info?.schedules?.first { $0.db == database } }
    var enabled: Bool { server.online && !server.loading && !locked && server.receipt == nil }
    var ongoing: Bool { jobs.contains(where:\.active) }

    func start() {
        guard !started else { return }
        started = true
        alerts.start()
        var source = file
        if let index = CommandLine.arguments.firstIndex(of:"--profiles"), index+1 < CommandLine.arguments.count {
            external = true
            source = URL(fileURLWithPath:CommandLine.arguments[index+1])
        }
        if let identifier = Bundle.main.bundleIdentifier {
            let settings = UserDefaults.standard.persistentDomain(forName:identifier)
            protected = settings?["RequireUnlock"] as? Bool ?? false
            lockDelay = LockDelay(rawValue: settings?["LockDelayMinutes"] as? Int ?? 0) ?? .immediate
        }
        locked = protected
        sessionStarted = !locked
        do {
            if external || FileManager.default.fileExists(atPath:source.path) {
                let input = try JSONDecoder().decode([Profile].self, from:Data(contentsOf:source))
                guard Set(input.map(\.id)).count == input.count, Set(input.map(\.name)).count == input.count else { throw Failure("В профилях есть повторяющиеся серверы.") }
                profiles = input
            }
        } catch { notice = "Не удалось открыть профили. " + error.localizedDescription }
        readFolders()
        readDownloads()
        let arguments = CommandLine.arguments
        func argument(_ name: String) -> String? {
            guard let index = arguments.firstIndex(of:name), index+1 < arguments.count else { return nil }
            return arguments[index+1]
        }
        selected = profiles.first(where:{ $0.name == argument("--server") })?.id ?? profiles.first?.id ?? ""
        database = argument("--database") ?? ""
        if !external, argument("--server") == nil,
           let data = try? Data(contentsOf:selectionFile),
           let values = try? JSONDecoder().decode([String].self,from:data), values.count == 2,
           let saved = profiles.first(where:{ checksum(Data($0.id.utf8)) == values[0] }) {
            selected = saved.id
            database = values[1]
        }
        refreshAll()
    }

    func save() {
        guard !external else {
            notice = "Демонстрационный режим. Изменения профилей действуют до выхода."
            return
        }
        do {
            try FileManager.default.createDirectory(at:directory, withIntermediateDirectories:true, attributes:[.posixPermissions:0o700])
            try JSONEncoder().encode(profiles).write(to:file,options:.atomic)
            try FileManager.default.setAttributes([.posixPermissions:0o600],ofItemAtPath:file.path)
        } catch { notice = "Не удалось сохранить профили. " + error.localizedDescription }
    }

    func select(_ id:String, db:String = "") {
        if !selected.isEmpty, !database.isEmpty { lastDatabase[selected] = database }
        journalID = ""
        journalErrors = false
        selected = id
        let remembered = lastDatabase[id] ?? ""
        let fallback = info?.databases?.contains(remembered) == true ? remembered : info?.databases?.first ?? ""
        let desired = db.isEmpty ? remembered : db
        if !db.isEmpty && info?.databases?.contains(db) == true { missing[id] = nil }
        if let info, !desired.isEmpty, info.databases?.contains(desired) != true {
            missing[id] = (profile?.name ?? "") + "  ›  " + desired
        }
        database = missing[id] != nil ? "" : desired.isEmpty ? fallback : desired
        selectedID = copies.first?.id ?? ""
        if !external, !locked, !selected.isEmpty, !database.isEmpty {
            let values = [checksum(Data(selected.utf8)),database]
            try? JSONEncoder().encode(values).write(to:selectionFile, options:.atomic)
        }
    }

    func add(_ p:Profile) {
        guard allowAction() else { return }
        guard !profiles.contains(where:{ $0.id == p.id || $0.name == p.name }) else {
            notice = "Такое имя или подключение уже есть. Сначала проверьте старый профиль."
            return
        }
        area = .database
        profiles.append(p)
        save()
        select(p.id)
        request(p,interactive:true)
    }

    func remove() {
        guard allowAction() else { return }
        if let profile, downloads.contains(where:{ $0.profile == Mirror.key(profile) && $0.id == savingRequest }) {
            notice = "Дождитесь окончания сохранения копии на Mac."
            return
        }
        if let profile, mirrors.contains(where:{ $0.profile == Mirror.key(profile) }) {
            do { try updateFolders(mirrors.filter { $0.profile != Mirror.key(profile) }) }
            catch { notice = "Не удалось отключить автозагрузку. Проверьте права на папку ARCA."; return }
            pauseMirror()
        }
        if let profile {
            for entry in downloads where entry.profile == Mirror.key(profile) { clearDownload(entry.id) }
        }
        history.removeAll { $0.page.server == selected }
        profiles.removeAll { $0.id == selected }
        states[selected] = nil
        area = .database
        if !external { try? FileManager.default.removeItem(at:selectionFile) }
        select(profiles.first?.id ?? "")
        save()
    }

    func setLockDelay(_ value: LockDelay) {
        guard protected, allowAction() else { return }
        lockDelay = value
        UserDefaults.standard.set(value.rawValue, forKey: "LockDelayMinutes")
        cancelLockTimer()
        recordActivity()
    }

    // Не продлеваем сеанс первым нажатием после истечения срока, даже если macOS задержала таймер.
    @discardableResult
    func allowAction(at now: ContinuousClock.Instant = .now) -> Bool {
        if let deadline = lockDeadline, now >= deadline { lock() }
        return !locked
    }

    // Время обновляется только после входа и действий в ARCA. Опрос серверов сюда не попадает.
    @discardableResult
    func recordActivity(at now: ContinuousClock.Instant = .now) -> Bool {
        guard allowAction(at: now) else { return false }
        guard protected, lockDelay != .immediate else { return true }
        lockDeadline = now.advanced(by: .seconds(lockDelay.rawValue * 60))
        // На всю сессию достаточно одной задачи, даже при непрерывной прокрутке.
        if lockTask == nil {
            lockTask = Task { [weak self] in
                while !Task.isCancelled, let deadline = self?.lockDeadline {
                    do { try await ContinuousClock().sleep(until: deadline) }
                    catch { return }
                    guard !Task.isCancelled, self?.allowAction() == true else { return }
                }
            }
        }
        return true
    }

    func leftApplication() {
        if protected && lockDelay == .immediate && !locked { lock() }
        else { allowAction() }
    }

    private func cancelLockTimer() {
        lockTask?.cancel()
        lockTask = nil
        lockDeadline = nil
    }

    // Возвращаем управление форме создания копии без второго модального цикла.
    func chooseBackupFolder(_ panel:NSOpenPanel, in window:NSWindow, accept:@escaping (URL) -> Void) {
        guard allowAction(), activePanel == nil else { return }
        activePanel = panel
        panel.beginSheetModal(for:window) { [weak self] response in
            guard let self else { return }
            self.activePanel = nil
            guard response == .OK, self.recordActivity(), let url = panel.url else { return }
            accept(url)
        }
    }

    func chooseFile(_ panel: NSSavePanel) -> URL? {
        guard allowAction() else { return nil }
        activePanel = panel
        defer { activePanel = nil }
        guard panel.runModal() == .OK, recordActivity() else { return nil }
        return panel.url
    }

    func lock() {
        cancelLockTimer()
        challengeID = nil
        challenge?.invalidate()
        challenge = nil
        locked = true
        activePanel?.cancel(nil)
        notice = ""
    }

    func authenticate(toggle:Bool = false) {
        guard challenge == nil, !toggle || allowAction() else { return }
        let context = LAContext()
        let id = UUID()
        challengeID = id
        challenge = context
        let reason = toggle ? "Изменить настройки блокировки ARCA" : "Открыть профили ARCA"
        context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason:reason) { ok, _ in
            Task { @MainActor in
                guard self.challengeID == id else { return }
                self.challengeID = nil
                self.challenge = nil
                guard ok else { self.notice = "Вход отменён. Нажмите «Разблокировать» и пройдите проверку macOS."; return }
                if toggle {
                    self.cancelLockTimer()
                    self.protected.toggle()
                    UserDefaults.standard.set(self.protected,forKey:"RequireUnlock")
                } else {
                    self.locked = false
                    self.sessionStarted = true
                    self.refreshAll()
                }
                self.recordActivity()
            }
        }
    }

    func refreshAll() {
        for p in profiles { request(p) }
    }

    // Опрос принадлежит приложению. Повторное открытие окна не создаёт второй цикл.
    func startPolling() {
        guard started, polling == nil else { return }
        polling = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(2)) }
                catch { return }
                guard let self, !Task.isCancelled else { return }
                self.tick()
            }
        }
    }

    func tick() {
        allowAction()
        guard backgroundAllowed else { return }
        checkFolders()
        for p in profiles {
            guard let state = states[p.id], !state.loading else { continue }
            if let retry = state.retry, retry <= Date(), !state.keyChanged, !state.needsLogin {
                send(p, fields: ["op":"status"], interactive: false)
                continue
            }
            guard state.online, let time = state.time else { continue }
            let active = state.snapshot?.jobs?.contains(where:\.active) == true
            if Date().timeIntervalSince(time) > (active ? 1 : 45) { send(p, fields: ["op":"status"], interactive: false) }
        }
    }

    func acknowledge() {
        guard allowAction(), let profile, server.online, !server.loading, let pending = server.receipt else { return }
        do {
            try pending.clear(Receipt.file(profile,in:directory))
            clearDownload(pending.id)
            states[profile.id]?.receipt = nil
        } catch { notice = "Не удалось снять отметку запроса. Проверьте права на папку профилей." }
    }

    func submit(_ fields:[String:Any], saveTo folder:ArchiveFolder? = nil) {
        guard allowAction(), enabled, available(focus), (fields["db"] as? String ?? database) == database, let profile, let op = fields["op"] as? String,
              (folder == nil || op == "backup"), !ConfigRequest.synchronous.contains(op),
              fields["passphrase"] == nil, fields["accessKey"] == nil, fields["secretKey"] == nil else { return }
        let receipt = Receipt(id:UUID().uuidString,op:op,db:database,date:Date())
        var data = fields
        data["requestId"] = receipt.id
        states[profile.id]?.recovered = nil
        // Для расписания агент заменяет одну запись по имени базы и не добавляет задание.
        if op != "schedule" {
            let url = Receipt.file(profile,in:directory)
            do {
                try receipt.reserve(url)
                if let folder {
                    do { try reserveDownload(folder,receipt,profile) }
                    catch {
                        try receipt.clear(url)
                        notice = "Копирование не началось. Проверьте место и права на папку настроек ARCA."
                        return
                    }
                }
                states[profile.id]?.recent[database] = receipt
                states[profile.id]?.receipt = receipt
            } catch {
                if let previous = try? Receipt.load(url) {
                    states[profile.id]?.receipt = previous
                    request(profile)
                } else {
                    notice = "Команда не отправлена. Проверьте место и права на папку профилей ARCA."
                }
                return
            }
        }
        if fields["op"] as? String == "backup" { selectedID = "" }
        request(profile, fields:data, interactive:true)
    }

    func request(_ p:Profile, fields:[String:Any] = ["op":"status"], interactive:Bool = false,
                 download:Archive? = nil, destination:URL? = nil) {
        guard allowAction() else { return }
        send(p, fields: fields, interactive: interactive, download: download, destination: destination)
    }

    // После первого входа заблокированное окно разрешает здесь только фоновое чтение статуса.
    private func send(_ p: Profile, fields: [String:Any], interactive: Bool,
                      download: Archive? = nil, destination: URL? = nil) {
        if locked {
            guard sessionStarted, !interactive, fields.count == 1, fields["op"] as? String == "status",
                  profiles.contains(p), download == nil, destination == nil else { return }
        }
        guard states[p.id]?.loading != true,
              let input = try? JSONSerialization.data(withJSONObject:fields) else { return }
        let previous = states[p.id]?.snapshot
        let folder = destination.flatMap { try? ArchiveFolder($0.deletingLastPathComponent()) }
        guard destination == nil || folder != nil else { notice = ArchiveFolder.missing.localizedDescription; return }
        let receiptFile = Receipt.file(p,in:directory)
        if states[p.id]?.receipt == nil,
           let stored = try? Receipt.load(receiptFile) {
            states[p.id,default:Server()].receipt = stored
        }
        let requested = fields["requestId"] as? String
        let pending = states[p.id]?.receipt
        let transport = self.transport
        states[p.id,default:Server()].loading = true
        states[p.id]?.retry = nil
        Task {
            do {
                let result = try await Task.detached(priority:.userInitiated) { () -> Snapshot? in
                    let reply = try transport(p,input,interactive)
                    if let download, let destination {
                        guard let previous, let folder else { throw Failure("Сначала обновите состояние сервера.") }
                        try folder.receive(download,previous,destination.lastPathComponent) { reply }
                        return nil
                    }
                    return try JSONDecoder().decode(Snapshot.self,from:reply)
                }.value
                guard profiles.contains(p) else { return }
                if let result {
                    applySnapshot(result,to:p)
                    states[p.id]?.time = Date()
                    if let pending, let job = result.jobs?.first(where:{
                        $0.requestId == pending.id && $0.db == pending.db && $0.op == pending.op
                    }) {
                        states[p.id]?.recent[pending.db] = pending
                        try pending.clear(receiptFile)
                        states[p.id]?.receipt = nil
                        if requested == nil {
                            states[p.id]?.recovered = job.requestId
                        }
                    }
                    if selected == p.id {
                        if let id = requested ?? pending?.id, let job = result.jobs?.first(where:{ $0.requestId == id }),
                           job.db == database, let archive = job.archive, !archive.isEmpty {
                            selectedID = archive
                        } else if !copies.contains(where:{ $0.id == selectedID }) &&
                                    !jobs.contains(where:{ $0.active && $0.archive == selectedID }) {
                            selectedID = copies.first?.id ?? ""
                        }
                    }
                } else {
                    states[p.id]?.saved = destination
                    states[p.id]?.savedID = download?.id
                }
                states[p.id]?.error = nil
                states[p.id]?.keyChanged = false
                states[p.id]?.needsLogin = false
            } catch {
                guard profiles.contains(p) else { return }
                let failure = error as? Failure
                if requested != nil, let pending, let failure, !failure.uncertain {
                    clearDownload(pending.id)
                    do {
                        try pending.clear(receiptFile)
                        states[p.id]?.receipt = nil
                    } catch { notice = "Не удалось обновить отметку запроса. Проверьте права на папку профилей." }
                }
                if (failure?.kind == .agent && fields["op"] as? String != "status") || (download != nil && failure?.kind == .local) {
                    notice = p.name + ", " + error.localizedDescription
                } else {
                    states[p.id]?.keyChanged = failure?.keyChanged == true
                    states[p.id]?.needsLogin = failure?.kind == .authentication
                    states[p.id]?.error = error is DecodingError ?
                        "Агент вернул неполный ответ. Проверьте связь и версию агента." : error.localizedDescription
                    if failure?.kind == .network || failure?.kind == .preflight || error is DecodingError {
                        states[p.id]?.retry = Date().addingTimeInterval(20)
                    }
                }
            }
            states[p.id]?.loading = false
            checkDownloads()
        }
    }

    // Данные ключей не попадают в очередь, отметки незавершённых заданий и журнал.
    func configure(_ fields:[String:Any], opened:Focus? = nil) async throws {
        guard allowAction() else { throw Failure("Разблокируйте ARCA.") }
        if let opened, opened != focus { throw Failure("Выбор изменился. Откройте форму заново.") }
        if let scope = fields["scope"] as? String, scope.hasPrefix("db:"),
           info?.databases?.contains(String(scope.dropFirst(3))) != true {
            throw Failure("База больше недоступна. Выберите её заново.")
        }
        guard let op = fields["op"] as? String, ConfigRequest.synchronous.contains(op),
              let p = profile, enabled, info?.v2 == true else {
            throw Failure("Дождитесь подключения к агенту 2.0 и повторите действие.")
        }
        if op == "encryption" {
            guard info?.supportsEncryption == true, let disabled = fields["disabled"] as? Bool,
                  disabled == info?.encrypting, fields["confirm"] as? Bool == true,
                  let phrase = fields["passphrase"] as? String,
                  EncryptionInput.problem(phrase,repeatEntry:"",first:false) == nil else {
                throw Failure("Проверьте пароль и состояние шифрования сервера.")
            }
        }
        let input = try JSONSerialization.data(withJSONObject:fields)
        let transport = self.transport
        states[p.id]?.loading = true
        defer { states[p.id]?.loading = false }
        do {
            let updated = try await Task.detached(priority:.userInitiated) {
                let answer = try transport(p,input,true)
                return try JSONDecoder().decode(Snapshot.self,from:answer)
            }.value
            guard profiles.contains(p) else { throw Failure("Профиль уже закрыт.") }
            applySnapshot(updated,to:p)
            states[p.id]?.time = Date()
            states[p.id]?.error = nil

        } catch {
            if op == "encryption" {
                // Не выводим ответ удалённой стороны, он мог содержать присланный пароль.
                states[p.id]?.time = .distantPast
                if let failure = error as? Failure, failure.kind != .agent {
                    states[p.id]?.keyChanged = failure.keyChanged
                    states[p.id]?.needsLogin = failure.kind == .authentication
                    states[p.id]?.error = failure.keyChanged ? "Ключ сервера изменился. Сверьте отпечаток." : "Обновите подключение и проверьте состояние шифрования."
                    if failure.kind == .network { states[p.id]?.retry = Date().addingTimeInterval(20) }
                }
                throw Failure("Изменение не подтверждено. Закройте окно, обновите состояние сервера и проверьте текущий пароль.")
            }
            if let failure = error as? Failure, failure.kind != .agent {
                states[p.id]?.error = failure.localizedDescription
                states[p.id]?.keyChanged = failure.keyChanged
                states[p.id]?.needsLogin = failure.kind == .authentication
                if [.network,.preflight].contains(failure.kind) { states[p.id]?.retry = Date().addingTimeInterval(20) }
                throw failure
            }
            if op == "storeTest", fields["storeId"] != nil {
                // После отказа проверяем статус ровно один раз. Повторять запись объекта не нужно.
                states[p.id]?.time = .distantPast
            }
            if fields["accessKey"] != nil || fields["secretKey"] != nil {
                throw Failure("Не удалось подтвердить доступ. Проверьте адрес, регион, бакет и права на запись, чтение и удаление тестового объекта. Обновите состояние перед повтором.")
            }
            throw error
        }
    }

    func exportManifest(_ item:Archive) {
        guard let snap = info, item.db == database, !locked else { return }
        let opened = focus
        let panel = NSSavePanel()
        panel.nameFieldStringValue = item.localName + ".json"
        panel.title = "Паспорт восстановления"
        panel.message = "Сохранится только JSON. Для восстановления нужны сам архив и доступ к месту хранения. Выберите новое имя, если паспорт уже существует."
        guard let url = chooseFile(panel), available(opened) else { return }
        do {
            let folder = try ArchiveFolder(url.deletingLastPathComponent())
            try folder.saveManifest(item,snap,url.lastPathComponent)
            notice = "Паспорт сохранён. " + url.lastPathComponent
        } catch { notice = error.localizedDescription }
    }
    func download() {
        guard let profile, let archive, archive.checked, archive.fits else { return }
        let opened = focus
        let panel = NSSavePanel()
        panel.title = "Скачать и проверить SHA-256"
        panel.nameFieldStringValue = archive.localName
        panel.message = "Сохранится также файл восстановления .json без ключей. До 128 МиБ."
        guard let url = chooseFile(panel), available(opened) else { return }
        if FileManager.default.fileExists(atPath:url.path) {
            notice = "Выберите новое имя файла. ARCA сохраняет существующие копии."
            return
        }
        request(profile,fields:["op":"download","id":archive.id], interactive:true,download:archive,destination:url)
    }
}
