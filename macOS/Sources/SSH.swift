import Foundation
import CryptoKit

enum SSH {
    private static func run(_ tool:String, _ args:[String], input:Data = Data(), ask:Bool = false, name:String = "") throws -> Data {
        let process = Process()
        process.executableURL = URL(fileURLWithPath:"/usr/bin/" + tool)
        process.arguments = args
        var env = ["PATH":"/usr/bin:/bin", "LC_ALL":"C"]
        if let socket = ProcessInfo.processInfo.environment["SSH_AUTH_SOCK"], socket.hasPrefix("/") {
            env["SSH_AUTH_SOCK"] = socket
        }
        if ask {
            env["SSH_ASKPASS"] = Bundle.main.executablePath
            env["SSH_ASKPASS_REQUIRE"] = "force"
            env["DISPLAY"] = "ARCA"
            env["ARCA_ASK"] = "yes"
            env["ARCA_PROFILE"] = name
        }
        process.environment = env
        let out = Pipe(), err = Pipe(), stdin = Pipe()
        process.standardOutput = out
        process.standardError = err
        process.standardInput = stdin
        try process.run()
        DispatchQueue.global().async {
            try? stdin.fileHandleForWriting.write(contentsOf:input)
            try? stdin.fileHandleForWriting.close()
        }
        let errors = DispatchQueue(label:"arca.stderr")
        let diagnostics = NSMutableData()
        errors.async { diagnostics.append(err.fileHandleForReading.readDataToEndOfFile()) }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        errors.sync {}
        guard process.terminationStatus == 0 else {
            if tool == "ssh", process.terminationStatus == 1,
               let message = try? JSONSerialization.jsonObject(with:data) as? [String:Any],
               message["error"] is String { return data }
            let text = String(decoding:diagnostics as Data, as:UTF8.self)
            if text.contains("Permission denied") || text.contains("private key") {
                throw Failure("SSH отклонил вход. Проверьте пользователя и ключ. Зашифрованный ключ сначала разблокируйте в Терминале через ssh-add. Для второго фактора нажмите «Проверить связь».",kind:.authentication)
            }
            if text.contains("verification failed") || text.contains("IDENTIFICATION HAS CHANGED") {
                throw Failure("Ключ сервера изменён. Вход заблокирован. Сверьте отпечаток у администратора.", keyChanged:true)
            }
            throw Failure("Нет ответа сервера. Проверьте сеть и порт SSH. Для локального стенда проверьте Docker. Нажмите «Проверить связь», чтобы обновить журнал.",kind:tool == "ssh-keyscan" ? .preflight : .network)
        }
        return data
    }

    static func scan(_ profile:Profile) throws -> (pin:String, key:Data) {
        try profile.validate()
        let raw = try run("ssh-keyscan", ["-T","5","-p",String(profile.port),"-t","ed25519",profile.host])
        let line = String(decoding:raw,as:UTF8.self).split(whereSeparator:\.isNewline).first { !$0.hasPrefix("#") }
        let parts = line?.split(whereSeparator:\.isWhitespace) ?? []
        guard parts.count >= 3, parts[1] == "ssh-ed25519", let key = Data(base64Encoded:String(parts[2])) else {
            throw Failure("Сервер не предоставил ключ Ed25519.")
        }
        let pin = "SHA256:" + Data(SHA256.hash(data:key)).base64EncodedString().replacingOccurrences(of:"=", with:"")
        let entry = profile.port == 22 ? profile.host : "[\(profile.host)]:\(profile.port)"
        return (pin, Data("\(entry) ssh-ed25519 \(parts[2])\n".utf8))
    }

    static func call(_ profile:Profile, input:Data, interactive:Bool) throws -> Data {
        let current = try scan(profile)
        guard current.pin == profile.pin else {
            throw Failure("Ключ сервера изменён. Вход заблокирован. Сверьте новый отпечаток у администратора.", keyChanged:true)
        }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("arca-" + UUID().uuidString)
        try current.key.write(to:file,options:.withoutOverwriting)
        defer { try? FileManager.default.removeItem(at:file) }
        let options = ["StrictHostKeyChecking=yes","UserKnownHostsFile=\"\(file.path)\"","GlobalKnownHostsFile=/dev/null",
                       "HostKeyAlgorithms=ssh-ed25519","UpdateHostKeys=no","IdentitiesOnly=yes","PreferredAuthentications=publickey,keyboard-interactive",
                       "ForwardAgent=no","ClearAllForwardings=yes","ConnectTimeout=7","ServerAliveInterval=10",
                       "ServerAliveCountMax=2","PasswordAuthentication=no","NumberOfPasswordPrompts=1",
                       "BatchMode=" + (interactive ? "no" : "yes")]
        let args = ["-F","/dev/null","-T","-i",profile.key,"-p",String(profile.port),"-l",profile.user]
            + options.flatMap { ["-o",$0] } + [profile.host,"arca"]
        let reply = try run("ssh",args,input:input + Data([10]),ask:interactive,name:profile.name)
        if let obj = try? JSONSerialization.jsonObject(with:reply) as? [String:Any],
           let error = obj["error"] as? String, !error.isEmpty { throw Failure(String(error.prefix(350)),kind:.agent) }
        return reply
    }

    static func validated(_ data:Data, archive:Archive) throws -> Data {
        struct Reply: Decodable { let data:Data; let sha256:String }
        let reply = try JSONDecoder().decode(Reply.self,from:data)
        guard reply.sha256 == archive.sha256, checksum(reply.data) == archive.sha256,
              reply.data.count == archive.size else {
            throw Failure("Контрольная сумма или размер не совпадают. Файл не записан.")
        }
        return reply.data
    }

    static func download(_ data:Data, archive:Archive, to url:URL) throws {
        let bytes = try validated(data,archive:archive)
        do { try bytes.write(to:url,options:.withoutOverwriting) }
        catch { throw Failure("Не удалось записать архив. Проверьте свободное место, права на папку и выберите новое имя файла.") }
        guard checksum(try Data(contentsOf:url)) == archive.sha256 else {
            throw Failure("После записи SHA-256 не совпала. Не используйте этот файл.")
        }
    }
}
