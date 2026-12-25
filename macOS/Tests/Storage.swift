import Foundation

@main enum StorageCheck {
    static func check(_ value:Bool,_ message:String) throws {
        if !value { throw Failure("Сбой — " + message) }
        print("Пройдено — " + message)
    }
    @MainActor static func waitForDownload(_ model:Store) async throws {
        for _ in 0..<500 {
            if model.transfer == nil { return }
            try await Task.sleep(nanoseconds:50_000_000)
        }
        throw Failure("Превышено время загрузки")
    }
    @MainActor static func run() async throws {
        let args = CommandLine.arguments
        let profiles = try JSONDecoder().decode([Profile].self,from:Data(contentsOf:URL(fileURLWithPath:args[1])))
        let root = URL(fileURLWithPath:args[2]).appendingPathComponent(UUID().uuidString)
        let folder = root.appendingPathComponent("Копии")
        let fm = FileManager.default
        try fm.createDirectory(at:folder,withIntermediateDirectories:true)
        defer { try? fm.removeItem(at:root) }
        try check([0,1,2,5,11,21,22,114].map(bytesLabel) == ["0 байт","1 байт","2 байта","5 байт","11 байт","21 байт","22 байта","114 байт"],"русские формы единиц для байтов")
        try check([1024,1536,1048576,1073741824].map(bytesLabel) == ["1 КиБ","1,5 КиБ","1 МиБ","1 ГиБ"],"двоичные единицы и десятичная запятая")
        try check(bytesLabel(Archive.downloadLimit) == "128 МиБ" && bytesLabel(Archive.downloadLimit+1) == "Более 128 МиБ","один лишний байт не маскируется округлением")
        let sample = """
        {"cloud":true,"nodes":[{"name":"db","databases":["notes"]},{"name":"shop","databases":["shop/notes","shop/orders"]}],
         "databases":["notes","shop/notes","shop/orders"],
         "schedules":[{"db":"shop/notes","storage":"local","minutes":30,"next":"2026-12-25T02:16:00Z"}],
         "rules":[{"scope":"server","targets":["a"]},{"scope":"node:shop","targets":["b"]},{"scope":"db:shop/orders","targets":[]}],
         "archives":[{"id":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","created":"2026-12-25T02:14:01Z","db":"notes","size":135266304,"sha256":"4444444444444444444444444444444444444444444444444444444444444444","verified":true,"toc":true,"local":false,"cloud":"error","prefix":"cccccccccccccccccccccccccccccccc/db/notes/","replicas":{"a":"ok","b":"error"}},
         {"id":"b","created":"","db":"notes","size":1,"sha256":"","cloud":"ok"}]}
        """
        let s = try JSONDecoder().decode(Snapshot.self,from:Data(sample.utf8))
        try check(s.effective("db:shop/notes").ids == ["b"] && s.effective("db:notes").ids == ["a"] &&
                  s.effective("db:shop/orders").ids == [],"разные базы notes, наследование и локальное исключение")
        let a = s.archives![0]
        try check(a.sizeText == "129 МиБ" && !a.fits && s.archives![1].sizeText == "1 байт","единые размеры карточки и списка архивов")
        try check(a.checked && a.location == "S3 1/2" && a.hasProblem,"при cloud=error одна исправная реплика доступна для скачивания и восстановления")
        try check(s.archives![1].replica("default") == "ok","совместимость с архивом 1.1")
        let side = try JSONSerialization.jsonObject(with:a.manifest(s)) as! [String:Any]
        try check(side["objectKey"] as? String == "arca/cccccccccccccccccccccccccccccccc/db/notes/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.dump","префикс в имени объекта")
        let target = folder.appendingPathComponent("Паспорт.json")
        try ArchiveFolder(folder).saveManifest(a,s,target.lastPathComponent)
        try check(try Data(contentsOf:target) == a.manifest(s) && !a.fits,"экспорт паспорта для 129 МиБ без запроса на скачивание")
        try check(s.diskSchedules("node:shop") == ["shop/notes"] && s.diskSchedules("server").isEmpty,"исключения расписания Диск по охвату правила")
        let rule = ConfigRequest.rule(scope:"db:shop/notes",inherit:true,targets:["z"],keep:55)
        try check(rule["inherit"] as? Bool == true && rule["targets"] == nil && rule["keep"] == nil,"при возврате наследования исключения не отправляются")
        let dummy = Profile(name:"Пример",host:"example.invalid",port:22,user:"arca",key:"",pin:"sample")
        let guardClient = Store(directory:root,transport:{ _,input,_ in
            let fields = try JSONSerialization.jsonObject(with:input) as! [String:Any]
            if fields["requestId"] != nil { fatalError("Повтор секретного запроса") }
            throw Failure("marker-key",kind:.agent)
        })
        guardClient.profiles = [dummy]
        guardClient.states[dummy.id] = Store.Server(snapshot:s)
        guardClient.select(dummy.id,db:"notes")
        let other = Profile(name:"Второй",host:"other.invalid",port:22,user:"arca",key:"",pin:"sample")
        guardClient.profiles.append(other)
        guardClient.states[other.id] = Store.Server(snapshot:s)
        guardClient.area = .rules
        guardClient.select(other.id,db:"shop/notes")
        guardClient.area = .stores
        guardClient.select(dummy.id)
        try check(guardClient.database == "notes" && guardClient.copies.count == 2,"переключение узлов не путает одноимённые базы")
        guardClient.area = .matrix
        guardClient.select(other.id)
        guardClient.area = .database
        try check(guardClient.database == "shop/notes" && guardClient.copies.isEmpty && guardClient.activeRule?.ids == ["b"],"возврат к базе и её правилу после смены вкладки")
        guardClient.select(dummy.id)
        guardClient.changeTab(1)
        guardClient.visit(.rules)
        guardClient.visit(.matrix)
        guardClient.visit(.matrix)
        guardClient.visit(.database,server:other.id,db:"shop/notes")
        try check(guardClient.history.count == 4,"повторное нажатие Обзор не дублирует запись истории")
        guardClient.back()
        try check(guardClient.area == .matrix && guardClient.selected == dummy.id,"возврат с другого сервера в обзор")
        guardClient.back()
        try check(guardClient.area == .rules,"возврат из обзора к правилам")
        guardClient.back()
        try check(guardClient.area == .database && guardClient.database == "notes" && guardClient.tab == 1,"возврат к прежней базе и вкладке журнала")
        guardClient.back()
        try check(guardClient.history.isEmpty && guardClient.tab == 0,"возврат к архивам и очистка истории")
        guardClient.changeTab(1)
        guardClient.openArchive("b")
        try check(guardClient.tab == 0 && guardClient.selectedID == "b","кнопка архива открывает конкретную копию из журнала")
        guardClient.back()
        try check(guardClient.tab == 1,"после просмотра архива доступен возврат в журнал")
        guardClient.back()
        guardClient.selectedID = "b"
        guardClient.visit(.rules)
        guardClient.visit(.database, server:dummy.id, db:"notes")
        try check(guardClient.selectedID == "b" && guardClient.tab == 0, "из правил через боковую панель открывается прежняя копия")
        guardClient.changeTab(1, jobID:"проверка")
        guardClient.journalErrors = true
        guardClient.visit(.stores)
        guardClient.visit(.database, server:other.id, db:"notes")
        try check(guardClient.journalID.isEmpty && !guardClient.journalErrors && guardClient.tab == 0, "одноимённая база на другом сервере не получает чужой поиск")
        guardClient.visit(.database, server:dummy.id, db:"notes")
        try check(guardClient.journalID == "проверка" && guardClient.journalErrors && guardClient.tab == 1, "через боковую панель восстановлены журнал, поиск и фильтр")
        guardClient.openArchive("b")
        guardClient.back()
        try check(guardClient.tab == 1 && guardClient.journalID == "проверка" && guardClient.journalErrors, "возврат по истории сохраняет фильтры журнала")
        guardClient.changeTab(0)
        var restored = try JSONSerialization.jsonObject(with:Data(sample.utf8)) as! [String:Any]
        var copies = restored["archives"] as! [[String:Any]]
        for index in copies.indices { copies[index]["restored"] = "arca_test_result" }
        restored["archives"] = copies
        let checked = try JSONDecoder().decode(Snapshot.self,from:JSONSerialization.data(withJSONObject:restored))
        guardClient.applySnapshot(checked,to:dummy)
        guardClient.selectedID = ""
        try check(guardClient.copies.filter { guardClient.isSelected($0) }.count == 1 && guardClient.copies.allSatisfy { $0.spokenStatus.contains("Восстановление успешно") },"два восстановленных архива имеют один признак выбора при начальном показе")
        guardClient.selectedID = "b"
        try check(guardClient.copies.filter { guardClient.isSelected($0) }.map(\.id) == ["b"],"после смены выбора только второй архив помечен как выбранный")
        let opening = guardClient.focus
        let removed = try JSONDecoder().decode(Snapshot.self,from:Data(#"{"cloud":false,"databases":["shop/notes"]}"#.utf8))
        guardClient.applySnapshot(removed,to:dummy)
        for op in ["backup","schedule"] {
            guardClient.submit(["op":op,"db":"notes"])
            try check(!guardClient.available(opening) && guardClient.database.isEmpty && !guardClient.server.loading && guardClient.missing[dummy.id] != nil,"исчезновение базы блокирует открытую форму " + op)
        }
        guardClient.applySnapshot(s,to:dummy)
        guardClient.select(dummy.id)
        try check(guardClient.database.isEmpty,"после возврата базы нужно выбрать её вручную")
        guardClient.select(dummy.id,db:"notes")
        var concealed = false
        do { try await guardClient.configure(["op":"storeTest","secretKey":"marker-key"]) }
        catch { concealed = !error.localizedDescription.contains("marker-key") }
        try check(concealed && (try? fm.contentsOfDirectory(atPath:root.path).sorted()) == ["selection.json","Копии"],"отказ S3 скрывает секрет и не создаёт повтор")
        guard let p = profiles.first(where:{ $0.name == "Север" }) else { print("Пропуск — нет профиля Север"); return }
        let response = try SSH.call(p,input:Data(#"{"op":"status"}"#.utf8),interactive:false)
        let all = try JSONDecoder().decode(Snapshot.self,from:response)
        let ids = Set(all.archivesFor("shop/notes").filter { $0.checked && $0.size < 5_000_000 }.prefix(2).map(\.id))
        var sampleState = try JSONSerialization.jsonObject(with:response) as! [String:Any]
        sampleState["archives"] = (sampleState["archives"] as? [[String:Any]] ?? []).filter { ids.contains($0["id"] as? String ?? "") }
        let state = try JSONDecoder().decode(Snapshot.self,from:JSONSerialization.data(withJSONObject:sampleState))
        guard let item = state.archivesFor("shop/notes").first(where:{ $0.checked && $0.fits }) else {
            print("Пропуск — нет проверенных архивов shop/notes"); return
        }
        func client() -> Store {
            let model = Store(directory:root)
            model.start()
            model.profiles = [p]
            model.states[p.id] = Store.Server(snapshot:state)
            model.select(p.id,db:"shop/notes")
            model.readFolders()
            return model
        }
        let model = client()
        try model.setFolder(folder)
        // Каждый такт получателя запускает не больше одной загрузки. У стенда может быть несколько копий.
        for _ in state.archivesFor("shop/notes").filter({ $0.checked && $0.fits }) {
            try await waitForDownload(model)
            model.checkFolders()
            if model.transfer == nil { break }
        }
        try await waitForDownload(model)
        let path = folder.appendingPathComponent(item.localName)
        let bytes = try Data(contentsOf:path)
        try check(checksum(bytes) == item.sha256 && model.mirror?.completed.contains(item.id) == true,"Mac получил \(item.id), \(bytes.count) байт, SHA-256 \(item.sha256)")
        let file = try Data(contentsOf:path.appendingPathExtension("json"))
        let sidecar = try JSONSerialization.jsonObject(with:file) as! [String:Any]
        try check(sidecar["sha256"] as? String == item.sha256 && sidecar["db"] as? String == item.db &&
                  !String(decoding:file,as:UTF8.self).contains("secretKey"),"файл восстановления сохранён без ключей")
        let second = client()
        second.checkFolders()
        try check(second.transfer == nil && second.mirror?.completed.contains(item.id) == true,"повторный запуск не дублирует архив")
        let selected = second.mirror!
        try fm.removeItem(at:path)
        let report = try FolderReview.scan(selected,state)
        second.tick()
        try check(report.absent.contains(item.id) && second.transfer == nil && !fm.fileExists(atPath:path.path),"сверка находит удалённый файл без скрытого восстановления")
        try second.recoverMissing(report,for:selected)
        try await waitForDownload(second)
        try check(try Data(contentsOf:path) == bytes,"после подтверждения архив загружен повторно")
        let protected = Data("Изменено пользователем".utf8)
        try protected.write(to:path)
        let conflict = try FolderReview.scan(selected,state)
        try check(try Data(contentsOf:path) == protected && conflict.conflicts.contains(item.id),"сверка сохраняет конфликтующий файл")
        let previous = root.appendingPathComponent("Снятый том")
        try fm.moveItem(at:folder,to:previous)
        let config = second.mirror!.folder
        func unavailable() -> Bool {
            do { try config.withFolder { _ in () }; return false } catch { return true }
        }
        try check(unavailable() && !fm.fileExists(atPath:folder.path),"исчезнувшая папка не создаётся")
        try fm.createDirectory(at:folder,withIntermediateDirectories:false)
        try check(unavailable(),"подмена папки по тому же пути отклонена")
        let sentinel = Data("пользовательский файл".utf8)
        try sentinel.write(to:path)
        try second.setFolder(folder)
        try await waitForDownload(second)
        try check(try Data(contentsOf:path) == sentinel,"существующий архив сохранён без изменений")
        try fm.removeItem(at:path)
        try sentinel.write(to:path.appendingPathExtension("json"))
        try second.setFolder(folder)
        try await waitForDownload(second)
        try check(try Data(contentsOf:path.appendingPathExtension("json")) == sentinel,"существующий JSON сохранён без изменений")
        try fm.removeItem(at:path.appendingPathExtension("json"))
        let cold = Store(directory: root)
        cold.locked = true
        cold.profiles = [p]
        cold.states[p.id] = Store.Server(snapshot:state)
        cold.readFolders()
        cold.tick()
        try check(cold.transfer == nil && !cold.backgroundAllowed, "до первого входа автоматической загрузки нет")
        second.lock()
        second.nextAttempt = [:]
        second.tick()
        try await waitForDownload(second)
        try check(try Data(contentsOf:path) == bytes && second.locked && second.mirror?.completed.contains(item.id) == true,
                  "в заблокированном окне прежнее правило доставило архив по SSH с совпадением байтов")
        var rejected = false
        do { try second.setFolder(nil) } catch { rejected = true }
        try check(rejected && second.mirror != nil, "пока окно заблокировано, отключить правило нельзя")
        second.locked = false
        try second.setFolder(nil)
        try check(client().mirror == nil && fm.fileExists(atPath:path.path),"выключение сохраняется, копия остаётся")
    }
    @MainActor static func main() async {
        _ = umask(0o077)
        do { try await run() }
        catch { print(error.localizedDescription); exit(1) }
    }
}
