import Foundation
import Darwin

// Путь сам по себе недостаточен: вместо снятого тома может появиться каталог с тем же именем.
struct ArchiveFolder: Codable, Equatable {
    let path, volume: String
    let inode: UInt64

    init(_ url:URL) throws {
        path = url.resolvingSymlinksInPath().path
        let fd = open(path,O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw Self.missing }
        defer { close(fd) }
        (volume,inode) = try Self.identity(fd,path)
    }

    static let missing = Failure("Папка недоступна или подменена. Подключите исходный диск и проверьте права на папку.")
    static let conflict = Failure("Файл уже существует с другим содержимым. Выберите другую папку или новое имя. Старый файл сохранён.")
    static func identity(_ fd:Int32,_ path:String) throws -> (String,UInt64) {
        var attrs = stat()
        guard fstat(fd,&attrs) == 0 else { throw missing }
        let uuid = try? URL(fileURLWithPath:path).resourceValues(forKeys:[.volumeUUIDStringKey]).volumeUUIDString
        return (uuid ?? "dev-\(attrs.st_dev)",UInt64(attrs.st_ino))
    }

    func withFolder<T>(_ operation:(Int32) throws -> T) throws -> T {
        let fd = open(path,O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw Self.missing }
        defer { close(fd) }
        guard try Self.identity(fd,path) == (volume,inode) else { throw Self.missing }
        return try operation(fd)
    }

    func checkWritable() throws {
        try withFolder { fd in
            guard faccessat(fd,".",W_OK | X_OK,0) == 0 else {
                throw Failure("Нет доступа для записи. Выберите другую папку или проверьте права на диск.")
            }
        }
    }

    // Работа относительно одного открытого каталога исключает смену пути между проверкой и записью.
    func matches(_ fd:Int32,_ name:String,_ size:Int64,_ hash:String) throws -> Bool {
        guard !name.contains("/"), !name.utf8.contains(0), !name.isEmpty else { throw Self.conflict }
        var st = stat()
        if fstatat(fd,name,&st,AT_SYMLINK_NOFOLLOW) != 0 {
            guard errno == ENOENT else { throw Self.missing }
            return false
        }
        guard (st.st_mode & S_IFMT) == S_IFREG, st.st_size == size else { throw Self.conflict }
        let f = openat(fd,name,O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard f >= 0 else { throw Self.conflict }
        let file = FileHandle(fileDescriptor:f,closeOnDealloc:true)
        defer { try? file.close() }
        guard fstat(f,&st) == 0, (st.st_mode & S_IFMT) == S_IFREG, st.st_size == size,
              checksum(try file.read(upToCount:Int(size)+1) ?? Data()) == hash else { throw Self.conflict }
        return true
    }

    func write(_ data:Data,_ fd:Int32,_ name:String) throws {
        try Task.checkCancellation()
        let temporary = ".arca-" + UUID().uuidString
        let f = openat(fd,temporary,O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC,0o600)
        guard f >= 0 else { throw Failure("Проверьте права на папку и свободное место на выбранном диске.") }
        let file = FileHandle(fileDescriptor:f,closeOnDealloc:true)
        defer { try? file.close(); unlinkat(fd,temporary,0) }
        try file.write(contentsOf:data)
        try file.synchronize()
        try file.close()
        let hash = checksum(data)
        guard try matches(fd,temporary,Int64(data.count),hash) else { throw Self.missing }
        try Task.checkCancellation()
        guard renameatx_np(fd,temporary,fd,name,UInt32(RENAME_EXCL)) == 0 else {
            if errno == EEXIST { throw Self.conflict }
            throw Failure("Не удалось безопасно сохранить файл. Проверьте диск и выберите папку на томе APFS.")
        }
    }

    func receive(_ a:Archive,_ snap:Snapshot,_ name:String,fetch:() throws -> Data) throws {
        guard a.checked, a.fits else { throw Failure("Нужна проверенная копия до 128 МиБ включительно.") }
        let meta = try a.manifest(snap)
        let side = name + ".json"
        try withFolder { fd in
            let existing = try matches(fd,name,a.size,a.sha256)
            let metadata = try matches(fd,side,Int64(meta.count),checksum(meta))
            if !existing {
                let data = try SSH.validated(try fetch(),archive:a)
                try write(data,fd,name)
            }
            if !metadata { try write(meta,fd,side) }
        }
    }
}

extension Archive {
    static let downloadLimit:Int64 = 128 * 1024 * 1024
    var fits:Bool { (0...Self.downloadLimit).contains(size) }
    var localName:String {
        let title = String(db.prefix(45).map { $0.isLetter || $0.isNumber ? $0 : "-" })
        let safe = id.range(of:"^[a-f0-9]{32}$",options:.regularExpression) != nil ? id : checksum(Data(id.utf8))
        return title + "-" + safe + ".dump"
    }
    func manifest(_ snap:Snapshot) throws -> Data {
        // В JSON попадают только разрешённые поля. Ключей и путей к профилям здесь нет.
        guard id.range(of:"^[a-f0-9]{32}$",options:.regularExpression) != nil,
              sha256.range(of:"^[a-f0-9]{64}$",options:.regularExpression) != nil,
              (prefix ?? "").isEmpty || prefix?.range(of:"^[a-f0-9]{32}/[a-zA-Z0-9_.-]{1,80}/[a-z][a-z0-9_]{0,62}/$",options:.regularExpression) != nil,
              size > 0, parsed(created) != nil else { throw Failure("Неполный паспорт архива. Обновите сведения на сервере.") }
        let entries = try addresses.map { key -> [String:String] in
            let d = snap.destination(key)
            if let endpoint = d?.endpoint, !endpoint.isEmpty {
                guard let u = URLComponents(string:endpoint), ["http","https"].contains(u.scheme),
                      u.host != nil, u.user == nil, u.password == nil, u.query == nil, u.fragment == nil,
                      u.path.isEmpty || u.path == "/" else { throw Failure("Проверьте адрес S3. Уберите параметры и данные доступа.") }
            }
            return ["id":key,"name":snap.destinationName(key),"provider":d?.provider ?? "",
                    "bucket":d?.bucket ?? "","region":d?.region ?? "","endpoint":d?.endpoint ?? "",
                    "status":replica(key) ?? "unknown"]
        }
        var record:[String:Any] = ["version":1,"id":id,"db":db,"sha256":sha256,"prefix":prefix ?? "",
            "objectKey":"arca/" + (prefix ?? "") + id + ".dump","created":created,"size":size,
            "targets":addresses,"stores":entries]
        if let encrypted { record["encrypted"] = encrypted }
        if let keyId, !keyId.isEmpty { record["keyId"] = keyId }
        return try JSONSerialization.data(withJSONObject:record,options:[.prettyPrinted,.sortedKeys,.withoutEscapingSlashes])
    }
}


extension ArchiveFolder {
    func saveManifest(_ item:Archive,_ snap:Snapshot,_ name:String) throws {
        let bytes = try item.manifest(snap)
        try withFolder { fd in
            guard !(try matches(fd,name,Int64(bytes.count),checksum(bytes))) else { throw Self.conflict }
            try write(bytes,fd,name)
        }
    }
}

struct FolderReview {
    var absent = Set<String>()
    var conflicts = [String]()
    var unknown = 0
    var matched = 0
    static func scan(_ rule:Mirror,_ snap:Snapshot) throws -> Self {
        var result = Self()
        let originals = snap.archivesFor(rule.db)
        try rule.folder.withFolder { fd in
            for id in rule.completed.sorted() {
                try Task.checkCancellation()
                guard let item = originals.first(where:{ $0.id == id }), item.fits else {
                    result.unknown += 1
                    continue
                }
                do {
                    let dump = try rule.folder.matches(fd,item.localName,item.size,item.sha256)
                    let meta = try item.manifest(snap)
                    let side = try rule.folder.matches(fd,item.localName + ".json",Int64(meta.count),checksum(meta))
                    if dump && side { result.matched += 1 }
                    else if item.checked { result.absent.insert(id) }
                    else { result.unknown += 1 }
                } catch { result.conflicts.append(id) }
            }
        }
        return result
    }
}
