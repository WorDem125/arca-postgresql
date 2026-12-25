import Foundation

// Файл хранит сведения для поиска задания в журнале. Команду из него выполнить нельзя.
struct Receipt: Codable, Equatable {
    let id, op, db: String
    let date: Date

    var title: String {
        ["copy":"Копирование в хранилище", "backup":"Создание копии", "verify":"Проверка", "restore":"Восстановление",
         "upload":"Выгрузка в S3"][op] ?? "Задание"
    }

    static func file(_ profile:Profile, in directory:URL) -> URL {
        let name = checksum(Data((profile.id + "|" + profile.pin).utf8))
        return directory.appendingPathComponent("pending-" + name + ".json")
    }

    static func load(_ url:URL) throws -> Receipt? {
        guard FileManager.default.fileExists(atPath:url.path) else { return nil }
        return try JSONDecoder().decode(Receipt.self,from:Data(contentsOf:url))
    }

    func reserve(_ url:URL) throws {
        try FileManager.default.createDirectory(at:url.deletingLastPathComponent(),
                                               withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        try JSONEncoder().encode(self).write(to:url,options:.withoutOverwriting)
    }

    func clear(_ url:URL) throws {
        if try Receipt.load(url) == self { try FileManager.default.removeItem(at:url) }
    }
}

enum Prompt {
    static func isOTP(_ prompt:String) -> Bool {
        let s = prompt.lowercased()
        let excluded = ["password","passphrase","secret","парол","фраз","pin:"]
        let codes = ["otp","verification code","one-time code","synchronization code","authentication code","token code","одноразов","код подтверждения"]
        return !excluded.contains(where:s.contains) && codes.contains(where:s.contains)
    }

    static func valid(_ code:String) -> Bool {
        (6...10).contains(code.utf8.count) && code.utf8.allSatisfy { (48...57).contains($0) }
    }
}
