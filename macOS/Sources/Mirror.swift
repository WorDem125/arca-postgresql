import SwiftUI

struct Mirror: Codable, Identifiable {
    let profile, db: String
    let folder: ArchiveFolder
    var completed = Set<String>()
    var id:String { profile + "/" + db }
    static func key(_ p:Profile) -> String { checksum(Data((p.id + "|" + p.pin).utf8)) }
}

extension Store {
    var mirrorID:String { (profile.map(Mirror.key) ?? "") + "/" + database }
    var mirror:Mirror? { mirrors.first { $0.id == mirrorID } }
    var mirrorFile:URL {
        directory.appendingPathComponent(external ? "demo-folders.json" : "folders.json")
    }
    func readFolders() {
        guard FileManager.default.fileExists(atPath:mirrorFile.path) else { return }
        do {
            mirrors = try JSONDecoder().decode([Mirror].self,from:Data(contentsOf:mirrorFile))
        } catch { notice = "Проверьте права и формат файла \(mirrorFile.lastPathComponent). Автозагрузка приостановлена." }
    }
    func updateFolders(_ list:[Mirror]) throws {
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        try JSONEncoder().encode(list).write(to:mirrorFile,options:.atomic)
        mirrors = list
    }
    func setFolder(_ url:URL?) throws {
        guard allowAction(), let p = profile, !database.isEmpty else { throw Failure("Сначала выберите базу.") }
        var list = mirrors.filter { $0.id != mirrorID }
        if let url { list.append(Mirror(profile:Mirror.key(p),db:database,folder:try ArchiveFolder(url))) }
        try updateFolders(list)
        pauseMirror()
        mirrorFailures[mirrorID] = nil
        nextAttempt = [:]
        checkFolders()
    }
    func pauseMirror() {
        transfer?.cancel()
        transfer = nil
        transferring = ""
    }
    func checkFolders() {
        checkDownloads()
        guard backgroundAllowed, transfer == nil, savingRequest == nil else { return }
        for rule in mirrors {
            guard let p = profiles.first(where:{ Mirror.key($0) == rule.profile }),
                  let state = states[p.id], state.online, !state.loading, let snapshot = state.snapshot else { continue }
            let pending = snapshot.archivesFor(rule.db).filter { $0.checked && !rule.completed.contains($0.id) }
            guard let item = pending.first(where:{ $0.fits && (nextAttempt[rule.id + "/" + $0.id] ?? .distantPast) < Date() }) else {
                if pending.isEmpty { mirrorFailures[rule.id] = nil }
                continue
            }
            let channel = transport
            transferring = rule.id
            transfer = Task.detached(priority:.utility) { [weak self] in
                var failure:String?
                do {
                    try rule.folder.receive(item,snapshot,item.localName) {
                        try Task.checkCancellation()
                        let request = try JSONSerialization.data(withJSONObject:["op":"download","id":item.id])
                        return try channel(p,request,false)
                    }
                } catch { failure = error.localizedDescription }
                if !Task.isCancelled { await self?.finishMirror(rule,item.id,failure) }
            }
            break
        }
    }
    func finishMirror(_ rule:Mirror,_ id:String,_ error:String?) {
        guard !Task.isCancelled, backgroundAllowed, let i = mirrors.firstIndex(where:{ $0.id == rule.id && $0.folder == rule.folder }) else { return }
        defer { pauseMirror() }
        let key = rule.id + "/" + id
        if let error {
            mirrorFailures[rule.id] = error
            nextAttempt[key] = Date().addingTimeInterval(60)
            return
        }
        var list = mirrors
        list[i].completed.insert(id)
        do {
            try updateFolders(list)
            nextAttempt[key] = nil
        } catch {
            mirrorFailures[rule.id] = "Копия сохранена. Проверьте права на папку настроек ARCA."
            nextAttempt[key] = Date().addingTimeInterval(60)
        }
    }

    var mirrorNote:String {
        guard let current = mirror else { return "Автозагрузка на Mac" }
        if mirrorFailures[current.id] != nil { return "Проверьте папку на Mac" }
        if transferring == current.id { return "Скачивание на Mac" }
        if !server.online { return "Автозагрузка приостановлена" }
        let pending = copies.filter { $0.checked && !current.completed.contains($0.id) }
        if pending.contains(where:{ !$0.fits }) { return "Не все копии загружены" }
        if !pending.isEmpty { return "В очереди на Mac  \(pending.count)" }
        return "Получено на Mac  \(current.completed.count)"
    }
}

struct MirrorSetup:View {
    @EnvironmentObject var model:Store
    @Environment(\.dismiss) var dismiss
    @LocalState private var message = ""
    @LocalState private var opened:Store.Focus?
    @LocalState private var review:FolderReview?
    @LocalState private var busy = false
    @LocalState private var confirm = false
    var body:some View {
        VStack(alignment:.leading,spacing:14) {
            Text("Автозагрузка на Mac").font(.title.bold())
            Text(model.displayPath).font(.headline)
            Text("ARCA скачает доступные и новые проверенные копии до 128 МиБ каждая. После первого входа можно закрыть окно. Автозагрузка продолжится, пока ARCA работает. Для выхода нажмите ⌘Q.")
            Text("Для каждого архива сохраняются файл .dump и описание .dump.json. ARCA проверяет SHA-256, не заменяет файлы и не удаляет их при ротации. Выберите защищённую папку со свободным местом.")
            if let rule = model.mirror {
                Divider()
                Text(model.mirrorNote).bold()
                Text(rule.folder.path).textSelection(.enabled)
                Button(busy ? "Сверяем файлы" : "Сверить папку") {
                    guard let snap = model.info, opened == model.focus else { return }
                    busy = true
                    review = nil
                    message = ""
                    Task {
                        defer { busy = false }
                        do { review = try await Task.detached { try FolderReview.scan(rule,snap) }.value }
                        catch { message = error.localizedDescription }
                    }
                }.disabled(busy || model.transferring == rule.id)
                if let review {
                    Text("Совпали  \(review.matched)    Отсутствуют  \(review.absent.count)    Конфликты  \(review.conflicts.count)    Недоступны  \(review.unknown)")
                    if !review.conflicts.isEmpty {
                        Text("Архив или паспорт отличается. Файлы оставлены без изменений. Сохраните новый паспорт из карточки архива под другим именем.").foregroundStyle(.orange)
                    }
                    if !review.absent.isEmpty || !review.conflicts.isEmpty {
                        ScrollView {
                            VStack(alignment:.leading) {
                                ForEach(review.absent.sorted(),id:\.self) { Text("Нет файла   " + $0) }
                                ForEach(review.conflicts,id:\.self) { Text("Конфликт   " + $0) }
                            }.font(.caption.monospaced()).textSelection(.enabled)
                        }.frame(height:46)
                    }
                    if !review.absent.isEmpty {
                        Button("Догрузить недостающие файлы") { confirm = true }
                            .confirmationDialog("Восстановить отсутствующие файлы, включая удалённые вручную?",isPresented:$confirm,titleVisibility:.visible) {
                                Button("Восстановить отсутствующие") {
                                    guard opened == model.focus else { return }
                                    do { try model.recoverMissing(review,for:rule); dismiss() }
                                    catch { message = error.localizedDescription }
                                }
                                Button("Отмена",role:.cancel) {}
                            }
                    }
                }
                if let error = model.mirrorFailures[rule.id] {
                    Text(error).foregroundStyle(.orange)
                    Button("Повторить сейчас") { model.nextAttempt = [:]; model.checkFolders() }
                }
                let skipped = model.copies.filter { $0.checked && !$0.fits }.count
                if skipped > 0 { Text("Пропущено из-за размера  \(skipped). Скачайте эти архивы с сервера вручную.").foregroundStyle(.orange) }
            }
            if !message.isEmpty { Text(message).foregroundStyle(.orange) }
            HStack {
                Button("Закрыть") { dismiss() }.keyboardShortcut(.cancelAction)
                if model.mirror != nil {
                    Button("Выключить") { apply(nil) }
                }
                Spacer()
                Button(model.mirror == nil ? "Выбрать папку и включить" : "Сменить папку") {
                    let panel = NSOpenPanel()
                    panel.canChooseDirectories = true
                    panel.canChooseFiles = false
                    panel.allowsMultipleSelection = false
                    panel.prompt = "Включить автозагрузку"
                    if let url = model.chooseFile(panel) { apply(url) }
                }.buttonStyle(.borderedProminent)
            }
        }.fixedSize(horizontal:false,vertical:true).padding(24).frame(width:540)
        .onAppear { opened = model.focus }
    }
    func apply(_ url:URL?) {
        guard opened == model.focus else { return }
        do { try model.setFolder(url); dismiss() }
        catch { message = error.localizedDescription }
    }
}


// Псевдоним сохраняет обёртку SwiftUI.State при сборке без плагина макросов Xcode.
typealias LocalState<Value> = SwiftUI.State<Value>

extension Store {
    func recoverMissing(_ review:FolderReview,for rule:Mirror) throws {
        guard let i = mirrors.firstIndex(where:{ $0.id == mirrorID && $0.id == rule.id && $0.folder == rule.folder }),
              allowAction(), !review.absent.isEmpty else { throw Failure("Сверьте выбранную папку заново.") }
        var list = mirrors
        list[i].completed.subtract(review.absent)
        try updateFolders(list)
        checkFolders()
    }
}
