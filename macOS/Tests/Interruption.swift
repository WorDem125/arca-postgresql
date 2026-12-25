import Foundation

// Имитация транспортного обрыва. Задания на настоящем сервере не запускаются.
final class TestChannel: @unchecked Sendable {
    private let lock = NSLock()
    private var sent = [String]()
    private var requestID: String?
    private let accepted: Bool
    init(accepted:Bool) { self.accepted = accepted }

    var operations: [String] {
        lock.lock()
        defer { lock.unlock() }
        return sent
    }

    func call(_ input:Data) throws -> Data {
        lock.lock()
        defer { lock.unlock() }
        let fields = try JSONSerialization.jsonObject(with:input) as! [String:Any]
        let op = fields["op"] as! String
        sent.append(op)
        if op != "status" {
            if accepted { requestID = fields["requestId"] as? String }
            throw Failure("Соединение прервано",kind:.network)
        }
        var jobs = [[String:String]]()
        if let requestID {
            jobs.append(["op":"restore","db":"orders","state":"done","id":"one","requestId":requestID])
        }
        let snapshot:[String:Any] = ["jobs":jobs,"databases":["orders"],"cloud":false]
        return try JSONSerialization.data(withJSONObject:snapshot)
    }
}

@main
enum InterruptionCheck {
    @MainActor static func waitForReply(_ model:Store) async throws {
        for _ in 0..<100 {
            if !model.server.loading { return }
            try await Task.sleep(nanoseconds:20_000_000)
        }
        throw Failure("Тайм-аут тестового канала")
    }

    static func check(_ value:Bool,_ label:String) throws {
        guard value else { throw Failure("Сбой — " + label) }
        print("Пройдено — " + label)
    }

    @MainActor static func scenario(accepted:Bool) async throws {
        let directory = URL(fileURLWithPath:CommandLine.arguments[1]).appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:directory) }
        let channel = TestChannel(accepted:accepted)
        let server = Profile(name:"Узел",host:"example.invalid",port:22,user:"arca",key:"",pin:"test")
        func client() -> Store {
            let model = Store(directory:directory,transport:{ _,input,_ in try channel.call(input) })
            model.profiles = [server]
            model.select(server.id)
            model.request(server)
            return model
        }
        let first = client()
        try await waitForReply(first)
        let command:[String:Any] = ["op":"restore","confirm":true,"target":"arca_test_control","id":"sample"]
        first.submit(command)
        first.submit(command)
        try await waitForReply(first)
        try check(!first.enabled && first.server.receipt != nil && first.server.status == "Нет связи","потеря ответа блокирует повторную отправку")
        try check(channel.operations == ["status","restore"],"двойное нажатие отправляет одну команду")
        let second = client()
        try await waitForReply(second)
        if accepted {
            try check(second.enabled && second.server.receipt == nil && second.jobs.count == 1 && second.server.recovered != nil,
                      "новый клиент нашёл прежнее восстановление по requestId")
        } else {
            try check(!second.enabled && second.server.receipt != nil && second.jobs.isEmpty,"нет записи в журнале, новый запуск заблокирован")
            second.submit(command)
            second.acknowledge()
            try check(second.enabled,"после ручной сверки блокировка снята без запуска")
        }
        second.lock()
        second.submit(command)
        second.refreshAll()
        try check(channel.operations == ["status","restore","status"],"после обрыва только status, при блокировке нет новых запросов")
        first.states[server.id]?.retry = Date.distantPast
        first.tick()
        try await waitForReply(first)
        try check(channel.operations == ["status","restore","status","status"],"автопроверка связи не повторила восстановление")
    }

    @MainActor static func main() async {
        _ = umask(0o077)
        do {
            try scenarioSafety()
            try await checkAutoLock()
            try recentJobs()
            try await scenario(accepted:true)
            try await scenario(accepted:false)
        } catch { print(error.localizedDescription); exit(1) }
    }

    @MainActor static func recentJobs() throws {
        let directory = URL(fileURLWithPath:CommandLine.arguments[1]).appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:directory) }
        let model = Store(directory:directory)
        let node = Profile(name:"Узел",host:"example.invalid",port:22,user:"arca",key:"",pin:"test")
        model.profiles = [node]
        func update(_ op:String,_ id:String,_ status:String,db:String = "orders",ids:[String] = ["a","b"],newer:String? = nil) throws {
            let item = ["op":op,"db":db,"id":id,"requestId":id,"state":status,"archive":"a","time":"2026-12-25T05:10:27Z"]
            let archives = ids.map { ["id":$0,"db":"orders","created":"","sha256":"","size":1] as [String:Any] }
            var jobs = [item]
            if let newer {
                jobs.insert(["id":"new","db":"orders","state":newer,"op":"schedule","time":"2026-12-25T05:10:27Z"],at:0)
            }
            let fields:[String:Any] = ["jobs":jobs,"databases":["orders","notes"],"cloud":false,"archives":archives]
            let data = try JSONSerialization.data(withJSONObject:fields)
            model.applySnapshot(try JSONDecoder().decode(Snapshot.self,from:data),to:node)
        }
        try update("verify","old","done")
        model.select(node.id,db:"orders")
        model.selectedID = "a"
        try check(model.lastAction == nil,"прошлая проверка не считается новой")
        for (index,op) in ["verify","verify","backup","restore","upload","copy"].enumerated() {
            let id = String(index)
            model.states[node.id]?.recent["orders"] = Receipt(id:id,op:op,db:"orders",date:Date())
            try check(model.lastAction == nil,"новый запрос скрывает предыдущий результат " + op)
            for status in ["queued","running","done"] {
                try update(op,id,status)
                try check(model.lastAction?.id == id && model.lastAction?.state == status,op + " №" + id + " " + status)
            }
        }
        try update("copy","5","done",ids:["b"])
        try check(model.archive?.id == "b" && model.lastAction == nil,"ротация не переносит результат удалённого архива на соседний")
        try update("copy","5","done",ids:[])
        try check(model.archive == nil && model.lastAction == nil,"после ротации последнего архива нет подтверждения")
        for state in ["error","running","queued","done"] {
            try update("copy","5","done",newer:state)
            try check(model.lastAction == nil && model.serverAction?.id == (state == "done" ? nil : "new"),
                      "новая запись расписания имеет приоритет в ту же секунду " + state)
        }
        try update("copy","5","error")
        try check(model.lastAction?.status == "Ошибка","ошибка доступна после завершения")
        model.selectedID = "b"
        try check(model.lastAction == nil,"у другой копии нет результата первой")
        model.selectedID = "a"
        model.changeTab(1,jobID:"5")
        try check(model.tab == 1 && model.journalID == "5","переход к конкретному заданию в журнале")
        model.select(node.id,db:"notes")
        try check(model.lastAction == nil && model.journalID.isEmpty,"другая база не наследует результат и поиск")
        model.select(node.id,db:"orders")
        try update("copy","5","done",db:"notes")
        try check(model.lastAction == nil,"совпадения номера без совпадения базы недостаточно")
    }

    @MainActor static func checkAutoLock() async throws {
        // Запуск из check.sh использует отдельный домен настроек тестовой программы.
        let defaults = UserDefaults.standard
        let previous = defaults.object(forKey: "LockDelayMinutes")
        defer { defaults.set(previous, forKey: "LockDelayMinutes") }
        let model = Store()
        model.leftApplication()
        try check(!model.locked, "выключенная защита не блокирует приложение")
        model.protected = true
        model.leftApplication()
        try check(model.locked, "без выбранной задержки блокировка мгновенная")
        model.setLockDelay(.fifteen)
        try check(model.lockDelay == .immediate, "при блокировке изменить время нельзя")
        let start = ContinuousClock.now.advanced(by: .seconds(1))
        for delay in [LockDelay.one, .five, .fifteen] {
            model.locked = false
            model.setLockDelay(delay)
            let seconds = delay.rawValue * 60
            try check(defaults.integer(forKey: "LockDelayMinutes") == delay.rawValue, "сохранение интервала \(delay.rawValue) мин")
            model.recordActivity(at: start)
            let last = start.advanced(by: .seconds(seconds - 1))
            try check(model.recordActivity(at: last), "нажатие перед истечением \(delay.rawValue) мин продлевает сеанс")
            model.leftApplication()
            model.allowAction()
            model.tick()
            try check(model.allowAction(at: last.advanced(by: .seconds(seconds - 1))), "новый срок \(delay.rawValue) мин отсчитывается от нажатия")
            try check(!model.recordActivity(at: last.advanced(by: .seconds(seconds))) && model.locked,
                      "после \(delay.rawValue) мин первый клик не попадает в прежнее окно")
        }
        model.locked = false
        model.recordActivity(at: start)
        model.leftApplication()
        model.allowAction(at: start.advanced(by: .seconds(890)))
        model.leftApplication()
        try check(!model.allowAction(at: start.advanced(by: .seconds(900))), "сворачивание и возврат без ввода не сдвигают срок")
        model.locked = false
        model.recordActivity(at: .now.advanced(by: .milliseconds(-899930)))
        await Task.yield()
        model.recordActivity()
        try await Task.sleep(for: .milliseconds(130))
        try check(!model.locked, "срабатывание прежнего таймера не блокирует после нового действия")
        model.lock()
        try check(!model.allowAction(), "ручная блокировка действует сразу")
        model.locked = false
        model.recordActivity(at: .now.advanced(by: .milliseconds(-899930)))
        for _ in 0..<50 where !model.locked { try await Task.sleep(for: .milliseconds(10)) }
        try check(model.locked, "без действий в активном окне таймер закрывает доступ")

        let dir = URL(fileURLWithPath:CommandLine.arguments[1]).appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:dir) }
        let channel = TestChannel(accepted:false)
        let p = Profile(name:"Тест",host:"example.invalid",port:22,user:"arca",key:"",pin:"sample")
        let client = Store(directory:dir, transport:{ _,data,interactive in
            guard !interactive else { throw Failure("Фоновый запрос открыл диалог входа") }
            return try channel.call(data)
        })
        client.start()
        client.profiles = [p]
        client.select(p.id)
        client.request(p)
        try await waitForReply(client)
        client.protected = true
        client.setLockDelay(.fifteen)
        client.recordActivity(at: .now.advanced(by: .seconds(-898)))
        client.states[p.id]?.time = .distantPast
        client.tick()
        try await waitForReply(client)
        try check(!client.allowAction(at: .now.advanced(by: .seconds(3))), "ответ сервера не продлевает сеанс")
        client.submit(["op":"restore","db":"orders","confirm":true])
        client.request(p,fields:["op":"backup"],interactive:true)
        client.remove()
        client.states[p.id]?.time = .distantPast
        client.tick()
        try await waitForReply(client)
        try check(channel.operations == ["status","status","status"] && client.locked && client.profile == p,
                  "после блокировки обновляется статус, восстановление, ручная копия и удаление профиля запрещены")
    }

    static func scenarioSafety() throws {
        try check(Prompt.isOTP("Verification code:") && !Prompt.isOTP("Enter passphrase for key:")
                  && !Prompt.isOTP("Password:") && !Prompt.isOTP("OTP password:"),
                  "серверный запрос пароля или кодовой фразы отклонён")
        try check(Prompt.valid("123456") && !Prompt.valid("12345") && !Prompt.valid("123456\n")
                  && !Prompt.valid("a1b2c3d4"),"одноразовый код ограничен цифрами")
        let archive = Archive(id:"sample",db:"orders",created:"",sha256:"",size:1,durationMs:1,
                              verified:true,toc:true,local:false,restored:nil,cloud:"ok",error:"Диск недоступен",restoredAt:nil)
        try check(archive.checked && archive.location == "В S3, сбой диска","проверенный архив в S3 доступен при отказе диска")
        let damaged = Archive(id:"bad",db:"orders",created:"",sha256:"",size:1,durationMs:1,
                              verified:false,toc:true,local:false,restored:nil,cloud:"ok",error:"SHA-256",restoredAt:nil)
        try check(!damaged.checked,"архив без подтверждённой SHA-256 заблокирован")
    }
}
