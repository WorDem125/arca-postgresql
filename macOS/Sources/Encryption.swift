import SwiftUI

struct EncryptionPage:View {
    @EnvironmentObject var model:Store
    let snap:Snapshot
    @LocalState private var changing = false
    @LocalState private var result = ""
    var body:some View {
        VStack(alignment:.leading,spacing:18) {
            PageTitle(title:"Шифрование архивов",subtitle:"Сервер «" + (model.profile?.name ?? "") + "»")
            if snap.supportsEncryption {
                ScrollView {
                    VStack(alignment:.leading,spacing:18) {
                        VStack(alignment:.leading,spacing:12) {
                            Label(snap.encrypting ? "Новые архивы шифруются" : "Новые архивы без шифрования",
                                  systemImage:snap.encrypting ? "lock.fill" : "lock.open").font(.title2.bold())
                            Text("Одна настройка для всех баз сервера, включая задания по расписанию. Уже созданные архивы не изменятся.")
                            if let id = snap.keyId, !id.isEmpty {
                                Text("Идентификатор ключа").foregroundStyle(.secondary)
                                Text(id).monospaced().textSelection(.enabled)
                            }
                            if snap.backupPending { Text("Дождитесь завершения резервирования").foregroundStyle(.orange) }
                            Button(snap.encrypting ? "Отключить шифрование" : "Включить шифрование") {
                                result = ""
                                changing = true
                            }.buttonStyle(.borderedProminent).disabled(!model.enabled || snap.backupPending)
                        }.padding(20).frame(maxWidth:.infinity,alignment:.leading)
                        .background(Color.accentColor.opacity(0.08),in:RoundedRectangle(cornerRadius:16))
                        if !result.isEmpty { Text(result).foregroundStyle(.secondary) }
                        Text("Как сохранить доступ к архивам").font(.headline)
                        Text("Сохраните пароль в надёжном месте вне сервера. Для импорта зашифрованного архива на другой сервер задайте там тот же пароль. Без него восстановить архив после потери сервера нельзя.")
                        Text("Агент использует age с scrypt. Пароль хранится в защищённом файле на сервере для работы расписания. При отключении он остаётся для расшифровки прежних архивов. Отключение не меняет пароль.")
                        Text("Шифрование защищает копии при отдельной утечке файлов. Человек с полным доступом к серверу может получить и пароль.").foregroundStyle(.secondary)
                    }.frame(maxWidth:.infinity,alignment:.leading).padding(.trailing,8)
                }
            } else {
                ContentUnavailableView("Функция недоступна",systemImage:"lock.slash",
                    description:Text("Обновите агент ARCA на сервере и нажмите «Проверить связь»."))
            }
        }
        .onChange(of:model.focus) { _,_ in changing = false }
        .sheet(isPresented:$changing) { LimitedSheet { EncryptionForm { result = $0 } } }
    }
}

struct EncryptionForm:View {
    @EnvironmentObject var model:Store
    @Environment(\.dismiss) var dismiss
    let completed:(String)->Void
    @LocalState private var opened:Store.Focus?
    @LocalState private var first = false
    @LocalState private var disabling = false
    @LocalState private var keyID:String?
    @LocalState private var phrase = ""
    @LocalState private var repeated = ""
    @LocalState private var confirm = false
    @LocalState private var sending = false
    @LocalState private var message = ""
    var issue:String? { EncryptionInput.problem(phrase,repeatEntry:repeated,first:first) }
    var valid:Bool {
        !sending && model.enabled && model.info?.backupPending != true && opened == model.focus && model.info?.supportsEncryption == true &&
        model.info?.keyId == keyID && model.info?.encrypting == disabling && issue == nil && confirm
    }
    var body:some View {
        VStack(alignment:.leading,spacing:15) {
            Text(disabling ? "Отключить шифрование" : "Включить шифрование").font(.title.bold())
            Text("Все базы сервера «" + (opened?.profile?.name ?? "") + "»").font(.headline)
            Text(disabling ? "Новые копии останутся без шифрования. Пароль сохранится на сервере для чтения прежних архивов." :
                 "Новые копии будут зашифрованы. Сохраните пароль вне сервера. Для импорта на другом сервере понадобится тот же пароль.")
            SecureField(first ? "Новый пароль шифрования" : "Текущий пароль шифрования",text:$phrase)
                .textFieldStyle(.roundedBorder).disabled(sending)
            if first {
                SecureField("Повторите пароль",text:$repeated).textFieldStyle(.roundedBorder).disabled(sending)
            }
            Text("От 16 до 256 байт UTF-8, без пробелов по краям и переносов строки. Введено байт  \(phrase.utf8.count)").font(.callout).foregroundStyle(.secondary)
            if !phrase.isEmpty, let issue { Text(issue).foregroundStyle(.orange) }
            Toggle(first ? "Я сохранил пароль вне сервера" : "Подтверждаю изменение для всех баз",isOn:$confirm).disabled(sending)
            if !message.isEmpty { Text(message).foregroundStyle(.orange) }
            HStack {
                Button("Отмена") { dismiss() }.keyboardShortcut(.cancelAction).disabled(sending)
                Spacer()
                if sending { ProgressView().controlSize(.small) }
                Button(disabling ? "Отключить" : "Включить") { submit() }
                    .buttonStyle(.borderedProminent).disabled(!valid)
            }
        }.fixedSize(horizontal:false,vertical:true).padding(24).frame(width:530)
        .onAppear {
            opened = model.focus
            first = model.info?.firstKey == true
            disabling = model.info?.encrypting == true
            keyID = model.info?.keyId
        }
        .onDisappear { phrase = ""; repeated = "" }
        .onChange(of:phrase) { _,_ in confirm = false }
        .onChange(of:repeated) { _,_ in confirm = false }
        .interactiveDismissDisabled(sending)
    }
    func submit() {
        guard valid, let opened else { return }
        let fields:[String:Any] = ["op":"encryption","confirm":true,"disabled":disabling,"passphrase":phrase]
        phrase = ""
        repeated = ""
        sending = true
        message = ""
        Task {
            defer { sending = false }
            do {
                try await model.configure(fields,opened:opened)
                guard model.info?.encrypting == !disabling else { throw Failure("Проверьте состояние сервера.") }
                completed(disabling ? "Шифрование новых архивов выключено" : "Шифрование новых архивов включено")
                dismiss()
            } catch { message = error.localizedDescription }
        }
    }
}
