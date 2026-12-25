import Foundation

// Заказанный архив уступает первое место в журнале более новой копии по расписанию.
private final class TestAgent: @unchecked Sendable {
    enum Case { case success, missing, conflict, damaged, large, unverified, denied, serverError, otherDB }
    let scenario:Case
    let archive = String(repeating:"c",count:32)
    let other = String(repeating:"d",count:32)
    let bytes = Data("Содержимое контрольного архива".utf8)
    private let lock = NSLock()
    private var request = ""
    private var calls = [String]()
    var sent:[String] { lock.lock(); defer { lock.unlock() }; return calls }
    init(_ scenario:Case) { self.scenario = scenario }

    func reply(_ data:Data) throws -> Data {
        lock.lock()
        defer { lock.unlock() }
        let fields = try JSONSerialization.jsonObject(with:data) as! [String:String]
        let op = fields["op"]!
        calls.append(op)
        if op == "backup" {
            precondition(Set(fields.keys) == ["op","db","storage","requestId"])
            if scenario == .denied { throw Failure("Отклонено",kind:.agent) }
            request = fields["requestId"]!
        }
        if op == "download" {
            precondition(fields["id"] == archive)
            let content = scenario == .damaged ? Data([1]) : bytes
            return try JSONSerialization.data(withJSONObject:["data":content.base64EncodedString(),"sha256":checksum(bytes)])
        }
        var snap:[String:Any] = ["cloud":false,"databases":["shop/notes","crm/notes"]]
        if !request.isEmpty {
            let state = op == "backup" ? "queued" : (scenario == .serverError ? "error" : "done")
            var jobs = [["id":"1","op":"backup","state":state,"db":"shop/notes","requestId":request,"archive":archive]]
            if op != "backup" {
                jobs.insert(["id":"2","op":"backup","state":"done","db":"shop/notes","archive":other],at:0)
                let info:[String:Any] = ["db":"shop/notes","created":"2026-12-25T02:16:00Z","id":other,"local":true,
                    "verified":true,"toc":true,"size":bytes.count,"sha256":checksum(bytes)]
                var target = info
                target["id"] = archive
                target["created"] = "2026-12-25T02:15:00Z"
                if scenario == .large { target["size"] = 134217729 }
                if scenario == .unverified { target["verified"] = false }
                if scenario == .otherDB { target["db"] = "crm/notes" }
                snap["archives"] = scenario == .serverError ? [info] : [info,target]
            }
            snap["jobs"] = jobs
        }
        return try JSONSerialization.data(withJSONObject:snap)
    }
}

@main enum DownloadChecks {
    @MainActor private static func wait(_ model:Store) async throws {
        for _ in 0..<400 {
            if !model.server.loading && model.savingRequest == nil { return }
            try await Task.sleep(for:.milliseconds(15))
        }
        throw Failure("Истекло время проверки сохранения")
    }
    @MainActor private static func test(_ test:TestAgent.Case,_ label:String) async throws {
        let root = URL(fileURLWithPath:CommandLine.arguments[1]).appendingPathComponent(UUID().uuidString)
        let fm = FileManager.default
        defer { try? fm.removeItem(at:root) }
        let url = root.appendingPathComponent("Контрольная папка")
        try fm.createDirectory(at:url,withIntermediateDirectories:true)
        let folder = try ArchiveFolder(url)
        try folder.checkWritable()
        let agent = TestAgent(test)
        let p = Profile(name:"Сервер",host:"example.invalid",port:22,user:"arca",key:"",pin:"проверка")
        func client() -> Store {
            let model = Store(directory:root,transport:{ _,bytes,_ in try agent.reply(bytes) })
            model.profiles = [p]
            model.select(p.id)
            model.readDownloads()
            return model
        }
        let one = client()
        one.request(p)
        try await wait(one)
        one.select(p.id,db:"shop/notes")
        let command = ["op":"backup","db":"shop/notes","storage":"local"]
        one.submit(command,saveTo:folder)
        try await wait(one)
        let saved = url.appendingPathComponent("shop-notes-" + agent.archive + ".dump")
        if test == .denied {
            precondition(one.downloads.isEmpty && one.server.receipt == nil && !one.notice.isEmpty)
        } else {
            precondition(one.downloads.count == 1 && one.mirrors.isEmpty && agent.sent == ["status","backup"])
            if test == .missing {
                try fm.moveItem(at:url,to:root.appendingPathComponent("Прежний каталог"))
                try fm.createDirectory(at:url,withIntermediateDirectories:false)
            }
            if test == .conflict { try Data([0]).write(to:saved) }
            let two = client()
            precondition(two.downloads.count == 1)
            two.select(p.id,db:"crm/notes")
            two.request(p)
            try await wait(two)
            precondition(two.server.online && two.downloads.isEmpty && two.mirrors.isEmpty)
            if test == .success {
                precondition(two.server.savedID == agent.archive && two.database == "crm/notes")
                let actual = try Data(contentsOf:saved)
                precondition(actual == agent.bytes && fm.fileExists(atPath:saved.path + ".json"))
                precondition(agent.sent == ["status","backup","status","download"])
            } else {
                precondition(two.server.saved == nil && !two.notice.isEmpty && two.server.failedDownloads.count == 1)
                if test == .conflict {
                    let actual = try Data(contentsOf:saved)
                    precondition(actual == Data([0]))
                } else { precondition(!fm.fileExists(atPath:saved.path)) }
                precondition(agent.sent.contains("download") == (test == .damaged))
            }
        }
        precondition(client().downloads.isEmpty && agent.sent.filter { $0 == "backup" }.count == 1)
        print("Пройдено. " + label)
    }

    @MainActor static func main() async throws {
        try await test(.success,"После перезапуска и смены базы сохранён заказанный архив, хотя копия по расписанию новее")
        try await test(.missing,"Подмена выбранной папки не приводит к записи в другую папку")
        try await test(.conflict,"Совпадение имени не приводит к замене чужого файла")
        try await test(.damaged,"Повреждённые данные не записаны")
        try await test(.large,"Для архива свыше 128 МиБ нет попытки скачивания")
        try await test(.unverified,"Непроверенный архив пропущен")
        try await test(.denied,"Отклонённая команда не оставляет разовую загрузку")
        try await test(.serverError,"После сбоя создания чужой архив не загружается")
        try await test(.otherDB,"Одноимённая база из другого контейнера исключена")
    }
}
