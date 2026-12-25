import Foundation

@main
enum Checks {
    static func check(_ condition:Bool,_ description:String) throws {
        guard condition else { throw Failure("Не пройдено — " + description) }
        print("Пройдено — " + description)
    }

    @MainActor static func main() {
        _ = umask(0o077)
        do { try run() }
        catch {
            print("Ошибка проверки — " + error.localizedDescription)
            exit(1)
        }
    }

    @MainActor static func run() throws {
        let args = CommandLine.arguments
        guard args.count == 3 else { throw Failure("Укажите файл профилей и временную папку") }
        let profiles = try JSONDecoder().decode([Profile].self, from:Data(contentsOf:URL(fileURLWithPath:args[1])))
        let directory = URL(fileURLWithPath:args[2])
        let profileDir = directory.appendingPathComponent("profiles-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:profileDir) }
        let firstRun = Store(directory:profileDir)
        firstRun.profiles = profiles
        firstRun.save()
        let secondRun = Store(directory:profileDir)
        secondRun.start()
        try check(!profiles.isEmpty && secondRun.profiles == profiles,"повторный запуск, сохранение профилей")
        let json = profileDir.appendingPathComponent("profiles.json")
        let permissions = try FileManager.default.attributesOfItem(atPath:json.path)
        let content = try String(contentsOf:json, encoding:.utf8)
        try check(permissions[.posixPermissions] as? Int == 0o600 && !content.contains("PRIVATE KEY"), "профили доступны только владельцу, содержимого ключей нет")
        var state = Store.Server()
        state.loading = true
        try check(state.status == "Подключение","доступная подпись загрузки")
        state.loading = false
        state.error = "Сбой"
        try check(state.status == "Нет связи","доступная подпись ошибки")
        state.keyChanged = true
        try check(state.status == "Ключ изменён" && !state.online,"проверка ключа отделена от сетевой ошибки")
        for p in profiles {
            print("Профиль — \(p.name)")
            try p.validate()
            var altered = p
            altered.pin = "SHA256:incorrect"
            let status = Data(#"{"op":"status"}"#.utf8)
            do {
                _ = try SSH.call(altered,input:status,interactive:false)
                throw Failure("Неверный отпечаток принят")
            } catch let e as Failure where e.keyChanged && e.localizedDescription.contains("заблокирован") {
                print("Пройдено — подменённый отпечаток блокирует вход")
            }
            let first = try SSH.call(p,input:status,interactive:false)
            let info = try JSONDecoder().decode(Snapshot.self,from:first)
            try check(info.databases?.isEmpty == false,"SSH и базы")
            let replay = try SSH.call(p,input:status,interactive:false)
            let result = try JSONDecoder().decode(Snapshot.self,from:replay)
            try check(result.databases == info.databases,"повторный SSH без ввода")
            for job in (info.jobs ?? []).prefix(4) { print("Задание \(job.id) — \(job.op) — \(job.state)") }
            if let item = info.archives?.first(where:{ $0.usable && $0.verified == true && $0.size < 5_000_000 }) {
                let url = directory.appendingPathComponent("check-\(UUID()).dump")
                defer { try? FileManager.default.removeItem(at:url) }
                let data = try SSH.call(p,input:JSONSerialization.data(withJSONObject:["op":"download","id":item.id]),interactive:false)
                try SSH.download(data,archive:item,to:url)
                let permissions = try FileManager.default.attributesOfItem(atPath:url.path)
                try check(permissions[.posixPermissions] as? Int == 0o600,"доступ к архиву только у владельца")
                let actual = try Data(contentsOf:url)
                try check(checksum(actual) == item.sha256, "архив \(item.id), \(item.size) байт, SHA-256 \(item.sha256)")
                var altered = try JSONSerialization.jsonObject(with:data) as! [String:Any]
                altered["data"] = Data([1,2,3]).base64EncodedString()
                let target = directory.appendingPathComponent("altered-\(UUID()).dump")
                do {
                    try SSH.download(JSONSerialization.data(withJSONObject:altered),archive:item,to:target)
                    throw Failure("Повреждение пропущено")
                } catch let e as Failure where e.localizedDescription.contains("не совпадают") {
                    try check(!FileManager.default.fileExists(atPath:target.path),"повреждённый ответ не записан")
                }
            } else { print("Пропуск скачивания — нет проверенного архива меньше 5 МБ") }
        }
    }
}
