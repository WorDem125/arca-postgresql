import Foundation

struct Node: Decodable, Identifiable {
    let name: String
    let databases: [String]?
    var id: String { name }
}

struct Destination: Decodable, Identifiable, Hashable {
    let id, name, provider: String
    let endpoint, region, bucket, checked, error: String?
    let managed, disabled: Bool?
    var active: Bool { disabled != true }
    var healthy: Bool { active && (error ?? "").isEmpty && parsed(checked ?? "") != nil }
    var status: String {
        if !active { return "Отключено" }
        if !(error ?? "").isEmpty { return "Ошибка проверки" }
        return healthy ? "Доступ проверен" : "Доступ не проверен"
    }
}

struct Provider: Decodable, Identifiable, Hashable {
    let id, name: String
    let endpoint, region: String?
}

struct StorageRule: Decodable, Identifiable, Equatable {
    let scope: String
    let targets: [String]?
    let keep: Int?
    var id: String { scope }
    var ids: [String] { targets ?? [] }
    var limit: Int { keep ?? 0 }
    var retention: String { limit == 0 ? "Без ротации" : "Хранить последние \(limit)" }
}

enum Area: String {
    case database, matrix, stores, rules, encryption
    var title: String {
        switch self {
        case .database: return "Архивы"
        case .matrix: return "Обзор"
        case .stores: return "Хранилища"
        case .rules: return "Правила"
        case .encryption: return "Шифрование"
        }
    }
}

func plainDB(_ db:String) -> String {
    String(db.split(separator:"/").last ?? "")
}

func bytesLabel(_ bytes:Int64) -> String {
    // В интерфейсе и при проверке лимита используем одну двоичную шкалу.
    if bytes < 1024 {
        let suffix = (11...14).contains(bytes % 100) ? "байт" :
            bytes % 10 == 1 ? "байт" : (2...4).contains(bytes % 10) ? "байта" : "байт"
        return "\(bytes) \(suffix)"
    }
    let units = ["КиБ","МиБ","ГиБ","ТиБ","ПиБ","ЭиБ"]
    var divisor:Int64 = 1024
    var index = 0
    while bytes / divisor >= 1024 && index < units.count - 1 {
        index += 1
        divisor *= 1024
    }
    let tenths = Int64((Double(bytes) * 10 / Double(divisor)).rounded())
    if bytes > Archive.downloadLimit && index == 1 && tenths == 1280 { return "Более 128 МиБ" }
    let fraction = tenths % 10 == 0 ? "" : ",\(tenths % 10)"
    return "\(tenths / 10)\(fraction) \(units[index])"
}

extension Snapshot {
    var v2: Bool { nodes != nil }
    var clusters: [Node] {
        if let nodes, !nodes.isEmpty { return nodes }
        return [Node(name:"PostgreSQL",databases:databases)]
    }

    func container(_ db:String) -> String {
        clusters.first { $0.databases?.contains(db) == true }?.name ?? String(db.split(separator:"/").first ?? "")
    }

    func path(_ db:String) -> String { container(db) + "  ›  " + plainDB(db) }
    func destination(_ id:String) -> Destination? { stores?.first { $0.id == id } }
    func destinationName(_ id:String) -> String { destination(id)?.name ?? (id == "default" ? "Основное S3" : id) }
    func label(_ scope:String) -> String {
        if scope.hasPrefix("db:") { return "База  " + path(String(scope.dropFirst(3))) }
        if scope.hasPrefix("node:") { return "Контейнер  " + String(scope.dropFirst(5)) }
        return "Весь сервер"
    }

    func inheritance(_ scope:String) -> String {
        if scope.hasPrefix("node:") { return "От контейнера " + String(scope.dropFirst(5)) }
        return "От сервера"
    }

    func parent(_ scope:String) -> String {
        if scope.hasPrefix("db:") { return "node:" + container(String(scope.dropFirst(3))) }
        return "server"
    }

    func assigned(_ scope:String) -> StorageRule? { rules?.first { $0.scope == scope } }

    // Сначала ищем собственное правило, затем поднимаемся от базы к контейнеру и серверу.
    func effective(_ scope:String) -> StorageRule {
        if let rule = assigned(scope) { return rule }
        if scope != "server" { return effective(parent(scope)) }
        return StorageRule(scope:"server",targets:!v2 && cloud ? ["default"] : [],keep:0)
    }

    func destinations(_ rule:StorageRule) -> String {
        rule.ids.isEmpty ? "Диск сервера" : rule.ids.map(destinationName).joined(separator:", ")
    }

    func archivesFor(_ db:String) -> [Archive] {
        (archives ?? []).filter { $0.db == db }.sorted { $0.created > $1.created }
    }

    func issues(_ db:String) -> [String] {
        let items = archivesFor(db)
        var result = [String]()
        if items.isEmpty { result.append("Нет копий") }
        if !items.isEmpty && !items.contains(where:\.restoredOK) { result.append("Нет восстановления") }
        if let latest = items.first, !latest.checked { result.append("Архив не проверен") }
        if items.contains(where:{ $0.hasProblem }) { result.append("Ошибка архива") }
        if jobs?.first(where:{ $0.db == db })?.state == "error" { result.append("Сбой задания") }
        if v2 && effective("db:" + db).ids.contains(where:{ destination($0)?.healthy != true }) {
            result.append("Проверьте S3")
        }
        return result
    }

    func stored(_ id:String) -> [Archive] {
        (archives ?? []).filter { $0.replica(id) == "ok" }
    }

    func diskSchedules(_ scope:String) -> [String] {
        let local = Set((schedules ?? []).filter { $0.storage == "local" && $0.minutes > 0 }.map(\.db))
        return applicable(scope).filter { local.contains($0) }
    }
    func applicable(_ scope:String) -> [String] {
        (databases ?? []).filter { db in
            let current = "db:" + db
            if current == scope { return true }
            if assigned(current) != nil { return false }
            let node = parent(current)
            if scope == node { return true }
            return scope == "server" && assigned(node) == nil
        }
    }
}

extension Archive {
    var addresses: [String] {
        var ids = targets ?? []
        for key in (replicas ?? [:]).keys.sorted() where !ids.contains(key) { ids.append(key) }
        if ids.isEmpty && ["ok","error","pending"].contains(cloud ?? "") { ids = ["default"] }
        return ids
    }

    func replica(_ id:String) -> String? {
        if let status = replicas?[id] { return status }
        if addresses == [id] && (replicas ?? [:]).isEmpty { return cloud }
        return nil
    }
    var hasProblem: Bool {
        cloud == "error" || !(error ?? "").isEmpty || replicas?.values.contains("error") == true || !checked
    }
    var okCount: Int { addresses.filter { replica($0) == "ok" }.count }
}

enum ConfigRequest {
    static let synchronous:Set<String> = ["encryption","rule","storeAdd","storeKeys","storeToggle","storeRename","storeTest"]
    static func rule(scope:String,inherit:Bool,targets:Set<String>,keep:Int) -> [String:Any] {
        var fields:[String:Any] = ["op":"rule","scope":scope,"confirm":true]
        if inherit && scope != "server" { fields["inherit"] = true }
        else { fields["targets"] = targets.sorted(); fields["keep"] = keep }
        return fields
    }
}

enum EncryptionInput {
    static func problem(_ phrase:String,repeatEntry:String,first:Bool) -> String? {
        guard (16...256).contains(phrase.utf8.count) else { return "Пароль должен занимать от 16 до 256 байт UTF-8" }
        guard !phrase.unicodeScalars.contains(where:{ $0.value == 0xfffd }) else { return "Проверьте кодировку символов в пароле" }
        guard !phrase.utf8.contains(0),
              !phrase.utf8.contains(13), !phrase.utf8.contains(10),
              phrase == phrase.trimmingCharacters(in:.whitespacesAndNewlines) else {
            return "Уберите переносы строк, нулевые символы и пробелы по краям"
        }
        // Сравниваем байты, поскольку визуально одинаковые символы могут иметь разные коды.
        guard !first || phrase.utf8.elementsEqual(repeatEntry.utf8) else { return "Пароли не совпадают" }
        return nil
    }
}

extension Snapshot {
    var supportsEncryption:Bool { encryption == "on" || encryption == "off" }
    var encrypting:Bool { encryption == "on" }
    var backupPending:Bool { jobs?.contains(where:{ $0.op == "backup" && $0.active }) == true }
    var firstKey:Bool { !encrypting && (keyId ?? "").isEmpty }
}


// Восстанавливаем размещение внутри доступной области с учётом второго экрана.
enum WindowPlacement {
    static func fit(_ rect:NSRect,inside screen:NSRect) -> NSRect {
        let w = min(screen.width,rect.width)
        let h = min(screen.height,rect.height)
        let x = min(max(screen.minX,rect.minX),screen.maxX - w)
        let y = min(max(screen.minY,rect.maxY - h),screen.maxY - h)
        return NSRect(x:x,y:y,width:w,height:h)
    }
    static func sheetHeight(_ value:CGFloat) -> CGFloat { min(500,ceil(value)) }
}
