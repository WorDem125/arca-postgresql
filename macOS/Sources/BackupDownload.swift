import Foundation

// Выбор папки относится к единственному запросу. Сервер получает только команду создания копии.
struct BackupDownload: Codable, Identifiable {
    let id, profile, db: String
    let folder: ArchiveFolder
}

extension Store {
    private var downloadDirectory: URL {
        directory.appendingPathComponent(external ? "demo-downloads" : "downloads", isDirectory:true)
    }
    private func downloadFile(_ id:String) -> URL {
        downloadDirectory.appendingPathComponent(checksum(Data(id.utf8)) + ".json")
    }
    func readDownloads() {
        let fm = FileManager.default
        guard fm.fileExists(atPath:downloadDirectory.path) else { return }
        do {
            for file in try fm.contentsOfDirectory(at:downloadDirectory,includingPropertiesForKeys:nil)
                where file.pathExtension == "json" {
                guard let entry = try? JSONDecoder().decode(BackupDownload.self,from:Data(contentsOf:file)),
                      downloadFile(entry.id).lastPathComponent == file.lastPathComponent else {
                    notice = "Не удалось прочитать задание сохранения на Mac. Проверьте копии в журнале."
                    continue
                }
                downloads.append(entry)
            }
        } catch { notice = "Проверьте доступ к папке заданий ARCA. Сохранение на Mac приостановлено." }
    }

    func reserveDownload(_ folder:ArchiveFolder,_ receipt:Receipt,_ p:Profile) throws {
        let entry = BackupDownload(id:receipt.id,profile:Mirror.key(p),db:receipt.db,folder:folder)
        try FileManager.default.createDirectory(at:downloadDirectory,withIntermediateDirectories:true,
                                                attributes:[.posixPermissions:0o700])
        try JSONEncoder().encode(entry).write(to:downloadFile(entry.id),options:.withoutOverwriting)
        downloads.append(entry)
    }
    func clearDownload(_ id:String) {
        guard downloads.contains(where:{ $0.id == id }) else { return }
        downloads.removeAll { $0.id == id }
        do { try FileManager.default.removeItem(at:downloadFile(id)) }
        catch { notice = "Проверьте права на папку заданий ARCA. После перезапуска приложение повторно сверит файлы." }
    }

    // Не выбираем самый свежий архив. За время ожидания может сработать расписание той же базы.
    func checkDownloads() {
        guard backgroundAllowed, transfer == nil, savingRequest == nil else { return }
        for entry in downloads {
            guard let p = profiles.first(where:{ Mirror.key($0) == entry.profile }),
                  let state = states[p.id], state.online, !state.loading, let snap = state.snapshot else { continue }
            guard let job = snap.jobs?.first(where:{ $0.requestId == entry.id && $0.db == entry.db && $0.op == "backup" }) else {
                if state.receipt?.id == entry.id { continue }
                finishDownload(entry,p,nil,"Задание отсутствует в журнале. Проверьте список копий на сервере.")
                continue
            }
            guard !job.active else { continue }
            guard let item = snap.archivesFor(entry.db).first(where:{ $0.id == job.archive }), item.checked else {
                finishDownload(entry,p,nil,"Нет доступного проверенного архива. Проверьте задание в журнале.")
                continue
            }
            guard item.fits else {
                finishDownload(entry,p,nil,"Архив превышает 128 МиБ. Получите его с сервера или из S3.")
                continue
            }
            let channel = transport
            savingRequest = entry.id
            Task.detached(priority:.utility) { [weak self] in
                do {
                    try entry.folder.receive(item,snap,item.localName) {
                        let query = try JSONSerialization.data(withJSONObject:["op":"download","id":item.id])
                        return try channel(p,query,false)
                    }
                    await self?.finishDownload(entry,p,item,nil)
                } catch {
                    await self?.finishDownload(entry,p,item,error.localizedDescription)
                }
            }
            return
        }
    }

    private func finishDownload(_ entry:BackupDownload,_ p:Profile,_ item:Archive?,_ error:String?) {
        if savingRequest == entry.id { savingRequest = nil }
        clearDownload(entry.id)
        guard profiles.contains(p) else { return }
        if let error {
            let retry = item == nil ? "" : " Для повторного сохранения выберите этот архив и нажмите «Скачать»."
            states[p.id]?.failedDownloads.insert(entry.id)
            notice = "\(p.name), \(entry.db). Сохранение в выбранную папку не завершено. " + error + retry
        } else if let item {
            let url = URL(fileURLWithPath:entry.folder.path,isDirectory:true).appendingPathComponent(item.localName)
            states[p.id]?.saved = url
            states[p.id]?.savedID = item.id
        }
    }
}
