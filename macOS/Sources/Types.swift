import Foundation
import CryptoKit

struct Failure: LocalizedError {
    let errorDescription: String?
    enum Kind { case local, network, preflight, authentication, key, agent }
    let kind: Kind
    var keyChanged: Bool { kind == .key }
    var uncertain: Bool { kind == .network }
    init(_ message: String, keyChanged: Bool = false, kind:Kind = .local) {
        errorDescription = message
        self.kind = keyChanged ? .key : kind
    }
}

struct Profile: Codable, Identifiable, Hashable {
    var name: String
    var host: String
    var port: Int
    var user: String
    var key: String
    var pin: String
    var id: String { "\(user)@\(host):\(port)" }

    func validate() throws {
        func matches(_ value: String, _ pattern: String) -> Bool {
            value.range(of: pattern, options:.regularExpression) != nil && !value.contains("\n")
        }
        guard matches(host, "^[A-Za-z0-9][A-Za-z0-9.:-]{0,252}$"),
              matches(user, "^[A-Za-z_][A-Za-z0-9_-]{0,62}$"),
              (1...65535).contains(port), !name.isEmpty, name.count < 64,
              name.rangeOfCharacter(from:.controlCharacters) == nil else {
            throw Failure("Проверьте название, адрес, порт и имя пользователя SSH.")
        }
        guard !key.hasSuffix(".pub"), key.hasPrefix("/"), !key.contains("%"), !key.contains("$"),
              FileManager.default.isReadableFile(atPath:key) else {
            throw Failure("Выберите доступный закрытый ключ SSH.")
        }
        let attrs = try FileManager.default.attributesOfItem(atPath:key)
        guard attrs[.type] as? FileAttributeType == .typeRegular,
              attrs[.ownerAccountID] as? UInt32 == getuid(),
              let mode = attrs[.posixPermissions] as? Int, mode & 0o077 == 0 else {
            throw Failure("Закрытый ключ должен быть обычным файлом вашего пользователя. Проверьте права чтения только для владельца и выберите сам файл без ссылки.")
        }
    }
}

struct Snapshot: Decodable {
    let databases: [String]?
    let archives: [Archive]?
    let jobs: [Job]?
    let schedules: [Schedule]?
    let cloud: Bool
    let encryption, keyId:String?
    let nodes: [Node]?
    let stores: [Destination]?
    let providers: [Provider]?
    let rules: [StorageRule]?
}

struct Job: Decodable, Identifiable {
    let id, op, state: String
    let db, message, time, archive, target, requestId: String?
    let durationMs: Int?
    var targets: [String]? = nil
    var active: Bool { state == "running" || state == "queued" }
    var title: String {
        ["copy":"Копирование в S3", "backup":"Создание копии", "verify":"Проверка архива", "upload":"Выгрузка в S3",
         "restore":"Восстановление", "schedule":"Расписание"][op] ?? op
    }
    var status: String {
        ["running":"В работе","done":"Готово","queued":"В очереди","error":"Ошибка"][state] ?? state
    }
}

struct Schedule: Decodable {
    let db, next: String
    let minutes: Int
    let storage: String?
}

struct Archive: Decodable, Identifiable {
    let id, db, created, sha256: String
    let size: Int64
    let durationMs: Int?
    let verified, toc, local: Bool?
    let restored, cloud, error, restoredAt: String?
    var targets: [String]? = nil
    var encrypted:Bool? = nil
    var keyId:String? = nil
    var retryAt: String? = nil
    var prefix: String? = nil
    var replicas: [String:String]? = nil
    var sizeText: String { bytesLabel(size) }
    var spokenStatus:String {
        [location,sizeText,restoredOK ? "Восстановление успешно" : "Восстановление не подтверждено"].joined(separator:", ")
    }
    var restoredOK: Bool { !(restored ?? "").isEmpty }
    var usable: Bool { local != false || cloud == "ok" || okCount > 0 }
    var checked: Bool { verified == true && toc == true && usable }
    var location: String {
        if addresses.count > 1 {
            return (local == true ? "Сервер и " : "") + "S3 " + String(okCount) + "/" + String(addresses.count)
        }
        switch (local != false, cloud) {
        case (true, "ok"): return "Сервер и S3"
        case (false, "ok"): return (error ?? "").isEmpty ? "Только S3" : "В S3, сбой диска"
        case (true, "error"): return "На сервере, сбой S3"
        case (true, "pending"): return "На сервере, идёт выгрузка"
        case (true, _): return "Диск сервера"
        default: return "Нет копии"
        }
    }
}

func checksum(_ bytes: Data) -> String {
    SHA256.hash(data:bytes).map { String(format:"%02x", $0) }.joined()
}

func parsed(_ value: String) -> Date? {
    let parser = ISO8601DateFormatter()
    parser.formatOptions.insert(.withFractionalSeconds)
    return parser.date(from:value) ?? ISO8601DateFormatter().date(from:value)
}

func timestamp(_ value: String?, compact:Bool = false) -> String {
    guard let value, let date = parsed(value) else { return "—" }
    let format = DateFormatter()
    format.locale = Locale(identifier:"ru_RU")
    format.dateFormat = compact ? "dd.MM.yy, HH:mm:ss" : "d MMM yyyy, HH:mm:ss O"
    return format.string(from:date)
}
