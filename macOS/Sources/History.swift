import SwiftUI

struct History: View {
    @EnvironmentObject var model:Store
    let restore: () -> Void
    let copy: () -> Void

    var body: some View {
        HStack(alignment:.top,spacing:18) {
            ScrollViewReader { reader in
                ScrollView {
                    LazyVStack(spacing:4) {
                        ForEach(model.copies) { item in
                            Button { model.selectedID = item.id } label: {
                                row(item)
                            }
                            .buttonStyle(.plain)
                            .accessibilityElement(children:.ignore)
                            .accessibilityLabel("Архив от " + timestamp(item.created))
                            .accessibilityValue(item.spokenStatus)
                            .accessibilityAddTraits(model.isSelected(item) ? [.isButton,.isSelected] : [.isButton])
                            .accessibilityIdentifier("archive-" + item.id)
                            .id(item.id)
                        }
                    }
                }.onChange(of:model.archive?.id) { _, value in
                    if let value { reader.scrollTo(value) }
                }
                .onChange(of:model.inspection,initial:true) { _,_ in
                    if let id = model.archive?.id { reader.scrollTo(id) }
                }
            }.frame(minWidth:215,idealWidth:248,maxWidth:266)
            Divider()
            if let item = model.archive {
                VStack(alignment:.leading,spacing:8) {
                    ScrollView { inspector(item) }.clipped().id(item.id + String(model.inspection))
                    Divider()
                    actions(item)
                }.frame(minWidth:360,maxWidth:.infinity)
            }
        }
    }

    @ViewBuilder func actions(_ item:Archive) -> some View {
            VStack(alignment:.leading,spacing:9) {
                HStack {
                    Button("Проверить архив",systemImage:"checkmark.shield") {
                        model.submit(["op":"verify","id":item.id])
                    }
                    Button("Восстановить",systemImage:"arrow.counterclockwise",action:restore)
                        .buttonStyle(.borderedProminent).disabled(!item.checked)
                }
                HStack {
                    Button("Скачать",systemImage:"arrow.down.circle",action:model.download).disabled(!item.checked || !item.fits)
                        .keyboardShortcut("s")
                    if let snap = model.info, snap.v2, (snap.stores ?? []).contains(where:{ $0.active && !item.addresses.contains($0.id) }) {
                        Button("Копировать в S3",systemImage:"doc.on.doc",action:copy).disabled(!item.checked)
                    }
                }
                if (item.cloud == "error" || (item.addresses.isEmpty && model.canUpload)) && item.usable {
                    Button(item.cloud == "error" ? "Повторить выгрузку" : "Выгрузить по правилу") {
                        model.submit(["op":"upload","id":item.id])
                    }.disabled(!item.checked)
                }
                if !item.fits { Text("Загрузка на Mac доступна до 128 МиБ.").foregroundStyle(.secondary) }
            }.disabled(!model.enabled || model.ongoing)
            Button("Сохранить паспорт JSON",systemImage:"doc.badge.arrow.up") {
                model.exportManifest(item)
            }.help("Сохранить сведения об архиве без скачивания файла")
    }

    func row(_ item:Archive) -> some View {
        let focused = model.isSelected(item)
        return VStack(alignment:.leading,spacing:6) {
            HStack {
                Image(systemName:item.restoredOK ? "checkmark.seal.fill" : "archivebox")
                    .foregroundStyle(item.restoredOK ? Color.green : .secondary)
                    .accessibilityHidden(true)
                Text(timestamp(item.created)).font(.headline).lineLimit(1).minimumScaleFactor(0.80)
                Spacer(minLength:0)
            }
            HStack {
                Text(item.location).foregroundStyle(item.cloud == "error" || !(item.error ?? "").isEmpty ? Color.orange : .secondary)
                Spacer()
                Text(item.sizeText).foregroundStyle(.secondary)
            }.font(.callout)
        }
        .padding(12).background(focused ? Color.accentColor.opacity(0.13) : .clear,in:RoundedRectangle(cornerRadius:12))
        .contentShape(Rectangle())
    }

    func check(_ name:String, _ passed:Bool) -> some View {
        HStack {
            Text(name)
            Spacer()
            Text(passed ? "Успешно" : "Нет подтверждения").foregroundStyle(passed ? Color.green : .secondary)
        }
    }

    func replicaList(_ item:Archive,_ snap:Snapshot) -> some View {
        VStack(alignment:.leading,spacing:6) {
            HStack {
                Label("Диск сервера",systemImage:"externaldrive")
                Spacer()
                Text(item.local == true ? "Сохранено" : "Нет на диске")
                    .foregroundStyle(item.local == true ? Color.green : .secondary)
            }
            ForEach(item.addresses,id:\.self) { id in
                let status = item.replica(id)
                HStack {
                    Label(snap.destinationName(id),systemImage:"cloud").lineLimit(1)
                    if snap.destination(id)?.active == false { Text("Отключено").font(.caption) }
                    Spacer()
                    Text(["ok":"В S3","pending":"Выгрузка","error":"Ошибка"][status ?? ""] ?? "Нет подтверждения")
                        .foregroundStyle(status == "ok" ? Color.green : status == "error" ? .orange : .secondary)
                }
            }
        }.font(.callout)
    }

    func inspector(_ item:Archive) -> some View {
        VStack(alignment:.leading,spacing:5) {
            HStack {
                Text("Архив от " + timestamp(item.created,compact:true)).font(.headline)
                Spacer()
                Text(item.sizeText + "    \(item.durationMs ?? 0) мс").foregroundStyle(.secondary)
            }
            Text(item.id).font(.system(.callout,design:.monospaced)).textSelection(.enabled)
            if item.encrypted == true {
                Label("Зашифровано с помощью age",systemImage:"lock.fill").font(.headline)
                if let key = item.keyId { Text("Ключ  " + key).font(.caption.monospaced()).textSelection(.enabled) }
                Text("Для открытия скачанного файла понадобится пароль шифрования сервера.").font(.callout).foregroundStyle(.secondary)
            } else if model.info?.supportsEncryption == true || item.encrypted == false {
                Label("Без шифрования",systemImage:"lock.open").foregroundStyle(.secondary).font(.callout)
            }
            if let snap = model.info, snap.v2 {
                replicaList(item,snap)
            } else { Label(item.location,systemImage:"externaldrive") }
            if let retry = item.retryAt, let date = parsed(retry), date > Date() {
                Text("Повторная выгрузка назначена на " + timestamp(retry)).foregroundStyle(.secondary)
            }
            if item.cloud == "error", (item.error ?? "").isEmpty, item.okCount == 0 {
                Text(item.local == true ? "На сервере сохранено. В облако не загружено." : "Облако недоступно.")
                    .foregroundStyle(.orange)
            }
            if let error = item.error, !error.isEmpty {
                Text(error).foregroundStyle(.orange)
                if item.local == false && item.usable && item.checked {
                    Text("Проверенная копия в S3 доступна для скачивания и восстановления. Проверьте диск и свободное место на сервере.")
                        .foregroundStyle(.secondary)
                }
            }
            Divider()
            check("SHA-256",item.verified == true)
            check("Оглавление pg_restore",item.toc == true)
            check("Восстановление",item.restoredOK)
            if item.restoredOK {
                Text("\(item.restored ?? "")  \(timestamp(item.restoredAt,compact:true))")
                    .font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
            }
            DisclosureGroup("Контрольная сумма") {
                Text(item.sha256).font(.system(.caption,design:.monospaced)).textSelection(.enabled)
            }.font(.callout)
            Divider()
            if let url = model.server.saved, model.server.savedID == item.id {
                Label("SHA-256 совпала  \(url.lastPathComponent)",systemImage:"checkmark.circle").lineLimit(1).truncationMode(.middle)
                Button("Показать в Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }.buttonStyle(.link)
            }
        }.padding(.vertical,5).padding(.trailing,6).frame(maxWidth:.infinity,alignment:.leading)
    }
}

struct Journal: View {
    @EnvironmentObject var model: Store
    var filtered:[Job] {
        model.jobs.filter { job in
            let text = [job.title,job.id,job.archive ?? "",job.target ?? "",job.message ?? ""].joined(separator:" ")
            return (!model.journalErrors || job.state == "error") && (model.journalID.isEmpty || text.localizedCaseInsensitiveContains(model.journalID))
        }
    }
    var body: some View {
        HStack {
            TextField("Поиск по заданию, ID или назначению",text:$model.journalID).textFieldStyle(.roundedBorder)
            if !model.journalID.isEmpty || model.journalErrors { Button("Сбросить") { model.journalID = ""; model.journalErrors = false } }
            Toggle("Только ошибки",isOn:$model.journalErrors).toggleStyle(.checkbox)
        }
        if filtered.isEmpty {
            ContentUnavailableView(model.jobs.isEmpty ? "Журнал пока пуст" : "Нет совпадений", systemImage:"list.bullet.rectangle")
        } else {
            ScrollView {
                LazyVStack(alignment:.leading,spacing:10) {
                    ForEach(filtered) { job in
                        VStack(alignment:.leading,spacing:5) {
                            HStack {
                                Text(job.title).font(.headline)
                                Text(job.status).foregroundStyle(job.state == "error" ? Color.orange : .secondary)
                                Spacer()
                                Text(timestamp(job.time)).foregroundStyle(.secondary)
                            }
                            if let ids = job.targets, let snap = model.info, !ids.isEmpty {
                                Text("Назначено  " + ids.map(snap.destinationName).joined(separator:", ")).foregroundStyle(.secondary)
                            }
                            if let target = job.target, !target.isEmpty { Text("Назначение  " + target) }
                            if let message = job.message, !message.isEmpty { Text(message) }
                            Text("Задание   \(job.id)").font(.system(.caption,design:.monospaced))
                            if let archive = job.archive, !archive.isEmpty {
                                Text("Архив     \(archive)").font(.system(.caption,design:.monospaced))
                            }
                        }.textSelection(.enabled)
                        Divider()
                    }
                }
            }
        }
    }
}

struct CopySheet: View {
    @EnvironmentObject var model:Store
    @Environment(\.dismiss) var dismiss
    @LocalState private var opened:Store.Focus?
    let item:Archive
    let snap:Snapshot
    @LocalState private var chosen = ""
    @LocalState private var source:Archive?

    var body: some View {
        let archive = source ?? item
        let available = (snap.stores ?? []).filter { $0.active && !archive.addresses.contains($0.id) }
        VStack(alignment:.leading,spacing:16) {
            Text("Создать ещё одну копию").font(.title.bold())
            Text((model.profile?.name ?? "") + "  ›  " + snap.path(archive.db)).font(.headline)
            Text(timestamp(archive.created) + "      " + archive.sizeText)
            Text(archive.id).monospaced().textSelection(.enabled)
            Picker("Хранилище",selection:$chosen) {
                Text("Выбрать").tag("")
                ForEach(available) { d in Text(d.name + ", " + d.status).tag(d.id) }
            }
            Text("Архив останется в текущих местах. Правило для следующих копий не изменится.")
                .foregroundStyle(.secondary)
            HStack {
                Button("Отмена") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button("Копировать в S3") {
                    guard model.available(opened), model.copies.contains(where:{ $0.id == archive.id && $0.checked }) else { return }
                    model.submit(["op":"copy","id":archive.id,"storeId":chosen])
                    dismiss()
                }.buttonStyle(.borderedProminent)
                    .disabled(!model.enabled || !available.contains(where:{ $0.id == chosen }) || !archive.checked)
            }
        }.padding(28).frame(width:500)
        .onAppear { opened = model.focus; source = item }
    }
}

// Одна строка над списком, высота не зависит от длины ответа сервера.
struct ActionResult:View {
    @EnvironmentObject var model:Store
    let job:Job
    var body:some View {
        let saving = !job.active && model.downloads.contains { $0.id == job.requestId }
        let failed = model.server.failedDownloads.contains(job.requestId ?? "")
        let saved = job.op == "backup" && job.archive != nil && model.server.savedID == job.archive
        let busy = job.active || saving
        let ok = job.state == "done" && !failed
        let color:Color = busy ? .accentColor : ok ? .green : .orange
        HStack(spacing:8) {
            if busy {
                ProgressView().controlSize(.small)
            } else {
                Image(systemName:ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .foregroundStyle(color).accessibilityHidden(true)
            }
            if saving {
                Text("Сохранение в выбранную папку").fontWeight(.medium)
            } else if saved, let url = model.server.saved {
                Text(job.state == "done" ? "Сохранено в папку" : "Файл сохранён, ошибка на сервере").bold()
                Button("Показать в Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                    .buttonStyle(.link).help(url.path)
            } else if failed {
                Text(job.state == "done" ? "Копия создана, сохранение в папку не завершено" : "Ошибка создания и сохранения копии").bold()
            } else {
                Text(job.title).fontWeight(.medium).fixedSize()
                Text(job.status).bold().fixedSize()
            }
            Text(timestamp(job.time,compact:true)).monospacedDigit().fixedSize()
            Text(job.db ?? "").truncationMode(.middle)
            Spacer(minLength:0)
            if let archive = job.archive, !archive.isEmpty {
                Text("Архив " + archive.prefix(6)).monospaced().fixedSize()
            }
            Text("№ " + job.id.prefix(8)).monospaced().fixedSize()
            if model.tab == 0 {
                Button("Журнал") { model.changeTab(1,jobID:job.id) }.buttonStyle(.link)
            }
        }
        .lineLimit(1).font(.caption).padding(.horizontal,7).frame(height:22)
        .background(color.opacity(0.10),in:RoundedRectangle(cornerRadius:6))
        .help([job.db,job.id,job.archive,job.message].compactMap{$0}.joined(separator:"\n"))
    }
}
