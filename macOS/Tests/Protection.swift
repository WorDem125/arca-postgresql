import Foundation
import LocalAuthentication

@main enum Protection {
    static func check(_ condition:Bool,_ name:String) throws {
        if !condition { throw Failure("Ошибка проверки. " + name) }
        print("Пройдено. " + name)
    }
    static func jobs() throws {
        func job(_ id:String,_ state:String,_ op:String = "backup") -> Job {
            Job(id:id,op:op,state:state,db:"sensitive",message:"sensitive",time:nil,archive:nil,target:nil,requestId:nil,durationMs:nil)
        }
        var watcher = JobObserver()
        try check(watcher.receive([job("1","done"),job("2","running")],server:"a",mode:.all).isEmpty,"Первый опрос не показывает историю")
        let current = [job("2","done"),job("2","done"),job("1","done"),job("3","error","verify")]
        let events = watcher.receive(current,server:"a",mode:.all)
        try check(events.count == 2 && events.last?.failed == true,"Два новых результата без дубликата из одного ответа")
        try check(watcher.receive(current,server:"a",mode:.all).isEmpty,"Повторный ответ не создаёт уведомлений")
        let summary = JobObserver.message(events)
        try check(!summary.0.contains("sensitive") && !summary.1.contains("sensitive") && summary.1.contains("Ошибок  1"),"Сводка ошибки и успеха не раскрывает имён или сообщений")
        try check(watcher.receive([job("1","done")],server:"b",mode:.all).isEmpty,"Начальный опрос другого сервера независим")
        let errors = watcher.receive([job("2","error","restore"),job("3","done")],server:"b",mode:.failures)
        try check(errors.count == 1 && errors[0].title == "Восстановление","Только ошибки пропускают успешное завершение")
        _ = watcher.receive([job("4","done")],server:"b",mode:.off)
        try check(watcher.receive([job("4","done")],server:"b",mode:.all).isEmpty,"Включение не повторяет пропущенные события")
    }
    static func passwords() throws {
        func ok(_ phrase:String) -> Bool { EncryptionInput.problem(phrase,repeatEntry:phrase,first:true) == nil }
        let test = String(repeating:"я",count:8)
        try check(ok(test) && !ok(String(test.dropLast())) && ok(String(repeating:"я",count:128)) && !ok(String(repeating:"я",count:129)),"Пределы 16 и 256 байт UTF-8")
        try check(!ok(test + " ") && !ok(" " + test) && !ok(test + "\n!") && !ok(test + "\r!") && !ok(test + "\0!") && !ok(test + "\r\n!"),"Обрамляющие пробелы, переносы строк и NUL запрещены")
        try check(EncryptionInput.problem(test + "é",repeatEntry:test + "e\u{301}",first:true) != nil,"Двойной ввод сравнивается по байтам")
    }
    @MainActor static func rpc() async throws {
        let p = Profile(name:"Тест",host:"example.invalid",port:22,user:"arca",key:"",pin:"sample")
        let root = URL(fileURLWithPath:CommandLine.arguments[1]).appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let phrase = UUID().uuidString
        let key = String(repeating:"b",count:32)
        func snapshot(_ encryption:String,_ key:String) -> Data {
            let state:[String:Any] = ["cloud":false,"databases":["orders"],"nodes":[],"encryption":encryption,"keyId":key]
            return try! JSONSerialization.data(withJSONObject:state)
        }
        let on = snapshot("on",key)
        let off = snapshot("off",key)
        let start = try JSONDecoder().decode(Snapshot.self,from:snapshot("off",""))
        let old = try JSONDecoder().decode(Snapshot.self,from:Data(#"{"cloud":false}"#.utf8))
        try check(!old.supportsEncryption && start.firstKey,"Старый агент распознан, первая настройка запрашивает повтор")
        let directory = root.appendingPathComponent("rpc")
        let model = Store(directory:directory,transport:{ _,request,_ in
            let obj = try JSONSerialization.jsonObject(with:request) as! [String:Any]
            guard obj["passphrase"] as? String == phrase, obj["confirm"] as? Bool == true,
                  obj["op"] as? String == "encryption", obj["requestId"] == nil else { throw Failure("Канал не соответствует контракту") }
            return obj["disabled"] as? Bool == true ? off : on
        })
        model.profiles = [p]
        model.states[p.id] = Store.Server(snapshot:start)
        model.select(p.id,db:"orders")
        func fields(_ off:Bool) -> [String:Any] { ["op":"encryption","confirm":true,"disabled":off,"passphrase":phrase] }
        try await model.configure(fields(false),opened:model.focus)
        try check(model.info?.encrypting == true && model.info?.keyId == key,"Ответ включения обновляет ключ и режим")
        try await model.configure(fields(true),opened:model.focus)
        try check(model.info?.encrypting == false && model.info?.firstKey == false,"После отключения сервер сообщает прежний идентификатор")
        model.submit(fields(false))
        try check(!model.server.loading && model.server.receipt == nil && !FileManager.default.fileExists(atPath:directory.path),"Секрет не записан на диск и не попал в очередь")
        let interrupted = Store(directory:directory,transport:{ _,_,_ in throw Failure(phrase,kind:.network) })
        interrupted.profiles = [p]
        interrupted.states[p.id] = Store.Server(snapshot:start)
        interrupted.select(p.id,db:"orders")
        var protected = false
        do { try await interrupted.configure(fields(false)) }
        catch { protected = !error.localizedDescription.contains(phrase) }
        try check(protected && !(interrupted.server.error ?? "").contains(phrase) && interrupted.server.receipt == nil,"При потере ответа пароль не попадает в интерфейс или очередь")
        var item = Archive(id:String(repeating:"a",count:32),db:"orders",created:"2026-01-01T00:00:00Z",sha256:String(repeating:"b",count:64),size:5,durationMs:nil,verified:true,toc:true,local:true,restored:nil,cloud:nil,error:nil,restoredAt:nil)
        let before = try JSONSerialization.jsonObject(with:item.manifest(start)) as! [String:Any]
        try check(before["encrypted"] == nil && before["keyId"] == nil,"Паспорт прежней версии не получает вымышленный ключ")
        item.encrypted = true
        item.keyId = key
        let json = try JSONSerialization.jsonObject(with:item.manifest(start)) as! [String:Any]
        try check(json["encrypted"] as? Bool == true && json["keyId"] as? String == key && json["passphrase"] == nil,"Паспорт сообщает о шифровании и идентификаторе без пароля")
    }
    @MainActor static func main() async {
        do {
            let frame = CGRect(x:-1280,y:30,width:1280,height:690)
            let previous = CGRect(x:-1220,y:70,width:1020,height:620)
            let overflowing = CGRect(x:-1670,y:-800,width:1560,height:2030)
            try check(WindowPlacement.fit(previous,inside:frame) == previous,"Окно в пределах экрана остаётся на месте")
            try check(WindowPlacement.fit(overflowing,inside:frame) == frame,"Восстановленное крупное окно помещается на втором экране")
            try check(WindowPlacement.sheetHeight(755) == 500 && WindowPlacement.sheetHeight(392.5) == 393,"Длинный лист ограничен 500 точками, короткий сохраняет естественную высоту")
            try jobs()
            let alerts = Alerts()
            try check(alerts.mode == .off && !alerts.canTest,"При запуске без разрешения пробная отправка недоступна")
            try passwords()
            try await rpc()
            let context = LAContext()
            let usable = context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics,error:nil)
            print("Доступность Touch ID без запроса отпечатка",usable && context.biometryType == .touchID)
        } catch { print(error.localizedDescription); exit(1) }
    }
}
