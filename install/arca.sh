#!/usr/bin/env bash
# Мастер подключения к уже работающей PostgreSQL 16 в Docker.
set -euo pipefail
umask 077
export LC_ALL=C
fail(){ printf 'Ошибка. %s\n' "$*" >&2; exit 1; }
ask(){ printf '%s ' "$1" >&2; IFS= read -r REPLY || exit 1; [[ -t 0 ]] || printf '\n' >&2; }
usage(){
cat <<'HELP'
Установка ARCA на сервере Linux
  sudo bash arca.sh --db arca-db --databases orders,notes --key /путь/client.pub
  sudo bash arca.sh --check     проверить установку без изменений
  sudo bash arca.sh --repair    предложить запуск остановленного агента и повторить проверку
  sudo bash arca.sh --rollback
Дополнительно
  --bucket ИМЯ        закрытый бакет Яндекса, IAM через метаданные ВМ
  --allow-cloud       дать агенту выход в интернет для последующей настройки S3 в клиенте
  --no-cloud          отключить внешний маршрут, основной бакет и дополнительные адреса
  --endpoints СПИСОК  дополнительные адреса HTTPS через запятую, без пути и порта
  --keep ЧИСЛО        начальное значение для правила сервера. Позже меняйте его в клиенте
  --adopt-role OID    привязать проверенную администратором роль прежней версии
  --image ИМЯ         заранее собранный образ, по умолчанию arca-agent:dev
  --yes               принять план без вопроса
  --no-ssh            только Docker, без учётной записи на хосте
  --state ПУТЬ        отдельный каталог состояния, по умолчанию /etc/arca
HELP
}
db= databases= key= bucket= keep=0 keep_set=0 adopt_role= image=arca-agent:dev state=/etc/arca
yes=0 rollback=0 ssh=1 check_only=0 repair=0 endpoints= endpoints_set=0 bucket_set=0 allow_cloud= cloud_mode=
node_master="$(cd "$(dirname "$0")" && pwd)/nodes.py"
while (($#)); do
 case "$1" in
  --db) db=$2;shift;;
  --databases) databases=$2;shift;;
  --key) key=$2;shift;;
  --bucket) bucket=$2;bucket_set=1;shift;;
  --allow-cloud) [[ "$cloud_mode" != off ]] || fail "Несовместимые режимы облака";cloud_mode=on;;
  --no-cloud) [[ "$cloud_mode" != on ]] || fail "Несовместимые режимы облака";cloud_mode=off;;
  --endpoints) endpoints=$2;endpoints_set=1;shift;;
  --image) image=$2;shift;;
  --state) state=$2;shift;;
  --keep) keep=$2;keep_set=1;shift;;
  --adopt-role) adopt_role=$2;shift;;
  --yes) yes=1;;
  --no-ssh) ssh=0;;
  --rollback) rollback=1;;
  --check) check_only=1;;
  --repair) repair=1;;
  --help|-h) usage;exit 0;;
  *) fail "Неизвестный параметр $1";;
 esac
 shift
done
[[ "$state" == /* && "$state" != / && ! -L "$state" ]] || fail "Нужен отдельный абсолютный путь"
[[ ! -e "$state" || -f "$state/owned" ]] || fail "В выбранном каталоге нет отметки ARCA"
if [[ -f "$state/owned" ]]; then
 IFS= read -r saved < "$state/owned"
 [[ "$saved" =~ ^[a-zA-Z0-9][a-zA-Z0-9_.-]*$ ]] || fail "Повреждён файл состояния"
 [[ -z "$db" || "$db" == "$saved" ]] || fail "Уже выбран другой сервер"
 db=$saved
 if [[ -f "$state/ssh" ]];then
  ssh=1
  [[ $(id -u arca 2>/dev/null) == "$(cat "$state/ssh")" ]] || fail "Изменился пользователь arca. Проверьте владельца."
 fi
elif ((rollback || check_only || repair));then fail "Установка не найдена. Проверьте путь --state.";fi
if ((ssh));then
 [[ "$EUID" = 0 && "$(uname -s)" == Linux ]] || fail "Для настройки SSH запустите мастер с sudo на Linux"
 for tool in sudo visudo ssh-keygen useradd userdel;do command -v "$tool" >/dev/null || fail "Не найден $tool";done
 [[ -x /usr/bin/docker && -x /usr/bin/sudo ]] || fail "Ожидаются /usr/bin/docker и /usr/bin/sudo"
fi
command -v docker >/dev/null || fail "Не найден Docker"
command -v openssl >/dev/null || fail "Не найден openssl"
docker info >/dev/null 2>&1 || fail "Docker недоступен. Проверьте службу Docker и права администратора."
if [[ "$(uname -s)" == Linux ]];then
 command -v flock >/dev/null || fail "Для защиты от одновременной установки нужен flock из util-linux."
 exec 9<"$0"
 flock -n 9 || fail "Другой экземпляр мастера уже выполняется. Дождитесь его завершения."
fi
# Повторная сборка не должна отключить ранее разрешённые адреса S3.
if ((!endpoints_set)) && [[ -f "$state/endpoints" ]];then endpoints=$(cat "$state/endpoints");fi
if ((!bucket_set)) && [[ -f "$state/bucket" ]];then bucket=$(cat "$state/bucket");fi
allow_cloud=0
if [[ -f "$state/allow-cloud" ]];then allow_cloud=$(cat "$state/allow-cloud");fi
[[ "$allow_cloud" = 0 || "$allow_cloud" = 1 ]] || fail "Проверьте сохранённый режим облака."
if [[ "$cloud_mode" = on ]];then allow_cloud=1;fi
if [[ "$cloud_mode" = off ]];then
 ((bucket_set==0 && endpoints_set==0)) || fail "Для --no-cloud не указывайте бакет и дополнительные адреса."
 allow_cloud=0
 endpoints=
 bucket=
fi
external=0
if [[ -n "$bucket" || -n "$endpoints" || "$allow_cloud" = 1 ]];then external=1;fi
if [[ -n "$endpoints" ]];then
 command -v python3 >/dev/null || fail "Для проверки дополнительных адресов нужен Python 3."
 python3 - "$endpoints" <<'PYTHON'
import re, sys
hosts = sys.argv[1].split(",")
label = r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?"
for h in hosts:
    if (len(h)>261 or not re.fullmatch(r"https://(?:"+label+r"\.)+[a-z][a-z0-9-]{0,62}",h)
            or h.endswith(("-", ".local", ".localhost", ".internal"))
            or h in ("https://metadata.google.internal","https://metadata.yandexcloud.net")):
        raise SystemExit("Укажите полные адреса HTTPS со строчными доменными именами без пути, порта, IP и данных входа.")
if len(set(hosts))!=len(hosts):
    raise SystemExit("Повторяющиеся адреса S3 недопустимы.")
PYTHON
fi
node_hook(){
 if [[ -f "$state/nodes-active" ]];then
  [[ -f "$node_master" ]] || fail "Установлены дополнительные узлы. Верните файл nodes.py рядом с arca.sh."
  command -v python3 >/dev/null || fail "Для дополнительных узлов нужен Python 3."
  python3 "$node_master" --state "$state" --main-phase "$1" --image "$image"
 fi
}
printf 'Контейнеры, образы и сети\n'
docker ps --format '{{.Names}}  {{.Image}}  {{.Networks}}'
if [[ -z "$db" ]];then ((yes==0)) || fail "Укажите --db"; ask "Введите имя контейнера PostgreSQL 16";db=$REPLY;fi
[[ "$db" =~ ^[a-zA-Z0-9][a-zA-Z0-9_.-]*$ ]] || fail "Неверное имя контейнера"
sql(){
 if (( $#>1 ));then
  docker exec -u postgres "$db" psql -XAtq -v ON_ERROR_STOP=1 -U postgres -d "$1" "${@:2}"
 else
  docker exec -i -u postgres "$db" psql -XAtq -v ON_ERROR_STOP=1 -U postgres -d "$1"
 fi
}
[[ $(docker inspect -f '{{.State.Running}}' "$db" 2>/dev/null) == true ]] || fail "Выбранная PostgreSQL остановлена или отсутствует. Проверьте docker ps -a и запустите штатный проект базы."
[[ $(sql postgres -c 'show server_version_num') == 16???? ]] || fail "Нужна PostgreSQL 16 с локальным административным доступом"
hba=$(sql postgres -c 'show hba_file')
[[ "$hba" == /* ]] || fail "Не найден pg_hba.conf"
if [[ -f "$state/cluster" ]];then
 [[ "$(cat "$state/cluster")" == "$(sql postgres -c 'select system_identifier from pg_control_system()')" ]] || fail "Под этим именем находится другой кластер"
fi
for pair in 'container arca-agent' 'network arca-link' 'network arca-cloud' 'volume arca-state' 'volume arca-secret' 'volume arca-vault';do
 read -r kind name <<< "$pair"
 if docker "$kind" inspect "$name" >/dev/null 2>&1;then
  [[ -f "$state/owned" ]] || fail "Имя занято сторонним ресурсом $name"
  field=Labels;[[ "$kind" != container ]] || field=Config.Labels
  [[ $(docker "$kind" inspect --format "{{index .$field \"arca.owner\"}}" "$name") == "arca-install-$db" ]] || fail "Чужой ресурс $name"
 fi
done
# У прежних установок вместо OID оставался пустой файл. Не меняем права
# до сверки атрибутов и проверки входа по прежнему секрету или сверки вручную.
role_id(){
 local record
 record=$(sql postgres -c "SELECT oid,rolsuper,rolcreaterole,rolreplication,rolbypassrls,
 EXISTS(SELECT 1 FROM pg_auth_members WHERE member=r.oid)
 FROM pg_roles r WHERE rolname='arca_worker'") || fail "Не удалось проверить роль"
 [[ -z "$record" || "$record" =~ ^[0-9]+\|f\|f\|f\|f\|f$ ]] || fail "У arca_worker есть лишние привилегии или членство в другой роли. Обратитесь к администратору PostgreSQL."
 printf '%s' "${record%%|*}"
}
save_role(){
 [[ "$1" =~ ^[0-9]+$ ]] || fail "Не удалось определить OID роли"
 printf '%s\n' "$1" > "$state/role.new"
 mv "$state/role.new" "$state/role"
}
role=$(role_id)
if [[ -f "$state/role" ]];then
 [[ -n "$role" ]] || fail "Прежняя роль arca_worker отсутствует. Сверьте кластер и восстановите роль перед повтором."
 if [[ -s "$state/role" ]];then
  [[ "$(cat "$state/role")" == "$role" ]] || fail "OID роли arca_worker изменился. Автоматическое изменение доступа заблокировано."
  [[ -z "$adopt_role" ]] || fail "Роль уже привязана. Уберите --adopt-role."
 else
  [[ -s "$state/cluster" ]] || fail "Не найден идентификатор прежнего кластера."
  if [[ -n "$adopt_role" ]];then
   [[ "$adopt_role" == "$role" && "$check_only" == 0 && "$repair" == 0 ]] || fail "Проверьте OID прежней роли и режим. Привязка доступна при установке и откате."
   printf 'Администратор подтвердил роль arca_worker с OID %s.\n' "$role"
  else
   former=
   if [[ -s "$state/bases" ]];then IFS=, read -r former _ < "$state/bases";fi
   # Сверяем первые правила при доступе по сети, чтобы trust не засчитывался как проверка пароля.
   [[ "$(sql postgres -c "SELECT auth_method FROM pg_hba_file_rules WHERE type LIKE 'host%' ORDER BY rule_number LIMIT 1")" == scram-sha-256 ]] &&
   [[ "$former" =~ ^[a-z][a-z0-9_]{0,62}$ && -f "$state/hba" ]] &&
   [[ "$(docker inspect -f '{{.State.Running}}' arca-agent 2>/dev/null)" == true ]] &&
   [[ "$(docker exec arca-agent sh -ec 'export PGPASSWORD="$(cat "$PGPASSWORD_FILE")" PGCONNECT_TIMEOUT=5; psql -XwAt -h "$1" -U arca_worker -d "$2" -c "SELECT oid FROM pg_roles WHERE rolname=current_user"' test "$db" "$former" 2>/dev/null)" == "$role" ]] ||
      fail "Не подтверждён вход по прежнему паролю. Проверьте прежний кластер и роль. После независимой сверки используйте --adopt-role OID при повторной установке."
   printf 'Прежний вход arca_worker подтверждён. OID %s запишется при установке или откате.\n' "$role"
  fi
 fi
else
 [[ -z "$role" && -z "$adopt_role" ]] || fail "Имя роли arca_worker занято или отсутствует отметка прежней установки. Проверьте каталог состояния."
fi

# Проверка схемы через pg_dump не гарантирует, что читаются значения последовательностей.
readable(){
 local missing
 missing=$(sql "$1" -c "SELECT count(*) FROM pg_class c JOIN pg_namespace n ON c.relnamespace=n.oid
 WHERE n.nspname='public' AND ((c.relkind IN ('r','p','m') AND NOT has_table_privilege('arca_worker',c.oid,'SELECT'))
 OR (c.relkind='S' AND NOT has_sequence_privilege('arca_worker',c.oid,'SELECT')))") || return 1
 if [[ "$missing" != 0 ]];then
  printf 'В базе %s недоступны объекты public (%s). Проверьте новые таблицы и последовательности. Для выдачи чтения существующим объектам повторите установку с прежними базами и ключом.\n' "$1" "$missing" >&2
  return 1
 fi
}

# Проверка не меняет права, пароли, сети или конфигурацию PostgreSQL.
check_vault(){
 docker run --rm --pull=never --network none --read-only --user 70:70 --cap-drop=ALL --log-driver none \
  -v arca-vault:/vault:ro -v arca-state:/data:ro -e ARCA_VAULT=/vault -w /data --entrypoint /arca "$1" check-vault ||
  fail "Не удалось сверить том arca-vault с журналом. Проверьте владельца, права и сохранность пароля. Не создавайте другой пароль поверх прежнего."
}
check_installation(){
 local agent=arca-agent db_name problem=0 running field name
 [[ -s "$state/bases" && -s "$state/cluster" ]] || fail "Нет активной установки. Проверьте путь --state и выполните установку."
 for name in arca-secret arca-state arca-vault; do
   [[ $(docker volume inspect -f '{{index .Labels "arca.owner"}}' "$name" 2>/dev/null) == "arca-install-$db" ]] ||
     fail "Том $name отсутствует или принадлежит другой установке. Не создавайте пустой том поверх утраченных данных. Сначала проверьте резервные копии."
 done
 running=$(docker inspect -f '{{.State.Running}}' "$agent" 2>/dev/null) ||
   fail "Контейнер агента отсутствует. Повторите установку с прежними базами, ключом и бакетом. Существующий том оставьте на месте."
 [[ $(docker inspect -f '{{.HostConfig.Privileged}} {{.Config.User}} {{len .HostConfig.PortBindings}}' "$agent") = "false postgres 0" ]] ||
   fail "Неожиданные права агента или публикация порта. Проверьте конфигурацию вручную."
 [[ $(docker inspect -f '{{range .Mounts}}{{.Name}}:{{.Destination}}:{{.RW}} {{end}}' "$agent") == *'arca-secret:/run/arca:false '* ]] ||
   fail "Файл доступа не подключён в режиме чтения. Проверьте том arca-secret."
 [[ $(docker inspect -f '{{range .Mounts}}{{.Name}}:{{.Destination}}:{{.RW}} {{end}}' "$agent") == *'arca-state:/data:true '* ]] ||
   fail "Отсутствует ожидаемый том архивов. Не запускайте агент до сверки тома."
 [[ $(docker inspect -f '{{range .Mounts}}{{.Name}}:{{.Destination}}:{{.RW}} {{end}}' "$agent") == *'arca-vault:/vault:true '* ]] ||
   fail "Нет тома пароля arca-vault. Для обновления версии 2.0 повторите установку с прежними настройками."
 docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$agent" | grep -Fx 'ARCA_VAULT=/vault' >/dev/null || fail "Проверьте ARCA_VAULT=/vault"
 check_vault "$(docker inspect -f '{{.Image}}' "$agent")"
 if [[ -f "$state/ssh" ]]; then
   cmp -s "$state/rpc" /usr/local/sbin/arca-rpc && cmp -s "$state/sudo" /etc/sudoers.d/arca &&
   cmp -s "$state/authorized_keys" /home/arca/.ssh/authorized_keys &&
   visudo -cf /etc/sudoers.d/arca >/dev/null ||
     fail "Изменились ограничения SSH. Сверьте ключ и установочные файлы с администратором. Автозамена запрещена."
 fi
 if [[ "$running" != true ]];then
   ((repair)) || fail "Агент остановлен. Для запуска той же установки выполните проверку с --repair."
   echo "Запустится только остановленный агент. Пропущенное задание расписания может выполниться сразу."
   if ((!yes));then ask "Запустить? Напишите да"; [[ "$REPLY" == да ]] || { echo "Отменено.";return 0; };fi
   # До запуска расписаний проверяем идентификаторы кластеров и служебных ролей.
   if [[ -f "$state/nodes-active" ]];then
     local image
     image=$(docker inspect -f '{{.Image}}' "$agent")
     node_hook preflight
   fi
   docker start "$agent" >/dev/null || fail "Не удалось запустить контейнер. Проверьте состояние томов и сети."
 fi
 printf '{"op":"status"}\n' | docker exec -i "$agent" /arca rpc >/dev/null ||
   fail "Журнал недоступен. Сохраните том arca-state и проверьте свободное место, владельца и права."
 if [[ -f "$state/ssh" ]]; then
   printf '{"op":"status"}\n' | sudo -u arca /usr/bin/sudo -n /usr/local/sbin/arca-rpc >/dev/null ||
     fail "Ограниченная команда не ответила. Проверьте sudoers и разрешение на запуск Docker."
   echo "Ограничения SSH и локальная команда проверены. Сетевой вход проверяется из клиента."
 fi
 IFS=, read -ra bases_check < "$state/bases"
 for db_name in "${bases_check[@]}";do
   [[ "$db_name" =~ ^[a-z][a-z0-9_]{0,62}$ ]] || fail "Неверная запись в списке баз"
   if ! readable "$db_name";then problem=1;continue;fi
   if docker exec "$agent" sh -ec 'export PGPASSWORD="$(cat "$PGPASSWORD_FILE")" PGCONNECT_TIMEOUT=6; pg_dump -w -Fc --schema-only -d "$1" >/dev/null' probe "$db_name" 2>/dev/null;then
     echo "Для базы $db_name доступны вход и чтение схемы"
   else
     echo "База $db_name недоступна. Проверьте сеть arca-link, доступ arca_worker и наличие базы. Пароль автоматически не менялся." >&2
     problem=1
   fi
 done
 docker exec "$agent" sh -ec 'test -w /data && df -Pk /data | tail -1' || fail "Том недоступен для записи. Сверьте права и свободное место."
 if docker exec "$agent" sh -c 'test -n "$ARCA_BUCKET"';then
   echo "S3 настроен. Для проверки чтения выберите облачный архив и нажмите «Проверить архив». Запись проверяйте новой копией."
 fi
 node_hook check
 ((problem==0)) || return 1
 echo "Локальные проверки пройдены. Проверку данных завершите восстановлением в новую базу."
}
if ((check_only || repair));then
 ((rollback==0)) || fail "Проверка и откат выполняются раздельно."
 check_installation
 exit 0
fi
if ((rollback));then
 [[ ! -f "$state/nodes-active" ]] || fail "Сначала отключите дополнительные узлы через nodes.py --rollback --name ИМЯ."
 printf 'Откат отсоединит ARCA от %s и отключит вход агента. Базы, архивы, журнал и том пароля arca-vault сохранятся.\n' "$db"
else
 node_hook preflight
 docker image inspect "$image" >/dev/null || fail "Сначала соберите образ агента"
 printf 'Доступные базы\n'
 sql postgres -c 'SELECT datname FROM pg_database WHERE datallowconn AND NOT datistemplate ORDER BY 1'
 if [[ -z "$databases" ]];then ((yes==0)) || fail "Укажите --databases";ask "Базы через запятую";databases=$REPLY;fi
 [[ "$databases" =~ ^[a-z][a-z0-9_]*(,[a-z][a-z0-9_]*)*$ ]] || fail "Имена должны состоять из строчных латинских букв, цифр и подчёркиваний"
 [[ -z "$bucket" || "$bucket" =~ ^[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]$ ]] || fail "Неверное имя бакета"
 [[ "$keep" =~ ^(0|[1-9][0-9]{0,4})$ && "$keep" -le 10000 ]] || fail "Укажите число копий от 0 до 10000"
 # Проверяем журнал до остановки прежнего агента. Только начальное правило берётся из ARCA_KEEP.
 if docker volume inspect arca-state >/dev/null 2>&1;then
  command -v python3 >/dev/null || fail "Для сверки прежнего журнала нужен Python 3."
  prior=$(docker run --rm --pull=never --network none --read-only --user 70:70 --cap-drop=ALL --log-driver none \
    -v arca-state:/data:ro --entrypoint sh "$image" -ec 'if test -f /data/state.json; then cat /data/state.json; else echo "{}"; fi' |
   python3 -c '
import json,re,sys
try:
    obj=json.load(sys.stdin)
    targets=[x["bucket"] for x in obj.get("stores") or [] if x.get("id")=="default"]
    rules=[x["keep"] for x in obj.get("rules") or [] if x["scope"]=="server"]
    if targets and (len(targets)!=1 or not re.fullmatch("[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]",targets[0])):
        raise ValueError
    if obj.get("rules") and (len(rules)!=1 or type(rules[0])!=int or rules[0]<0):
        raise ValueError
    key=obj.get("keyId","")
    if (key or obj.get("encryption")=="on") and not re.fullmatch("[a-f0-9]{32}", key):
        raise ValueError
    print(str(rules[0] if rules else "-")+"|"+(targets[0] if targets else "")+"|"+key)
except (TypeError,ValueError,KeyError,AttributeError):
    sys.exit("Проверьте формат журнала ARCA.")
') || fail "Не удалось проверить том arca-state. Агент не остановлен."
  IFS='|' read -r prior_keep prior_bucket prior_key <<< "$prior"
  if [[ -n "$prior_key" ]];then
    docker volume inspect arca-vault >/dev/null 2>&1 || fail "Не найден прежний том пароля arca-vault. Восстановите его перед установкой."
  fi
  if docker volume inspect arca-vault >/dev/null 2>&1;then check_vault "$image";fi
  if [[ "$prior_keep" != "-" && ! -f "$state/bucket" && "$cloud_mode" != off && "$bucket_set" == 0 && -s "$state/bases" ]];then
   bucket=$prior_bucket
  fi
  if [[ "$prior_keep" != "-" ]];then
   if ((keep_set)) && [[ "$prior_keep" != "$keep" ]];then
    fail "Действует правило сервера с keep=$prior_keep. Измените его в приложении в разделе «Правила хранения» и повторите установку без --keep."
   fi
   keep=$prior_keep
   printf 'Сохраняются действующие правила приложения. Отдельные правила баз и контейнеров имеют приоритет.\n'
  elif docker container inspect arca-agent >/dev/null 2>&1;then
   # В версии 1.1 настройки ещё не записывались в журнал.
   old_env=$(docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' arca-agent | sed -n -e '/^ARCA_BUCKET=/p' -e '/^ARCA_KEEP=/p')
   while IFS= read -r pair;do
    case "$pair" in
     ARCA_BUCKET=*) prior_bucket=${pair#*=};;
     ARCA_KEEP=*) if ((!keep_set));then keep=${pair#*=};fi;;
    esac
   done <<< "$old_env"
   [[ "$keep" =~ ^(0|[1-9][0-9]{0,5})$ ]] || fail "Проверьте прежнее значение ARCA_KEEP."
   if ((!bucket_set)) && [[ "$cloud_mode" != off && ! -f "$state/bucket" ]];then bucket=$prior_bucket;fi
  fi
  [[ -z "$bucket" || -z "$prior_bucket" || "$bucket" == "$prior_bucket" ]] ||
    fail "Менять основной бакет при повторной установке нельзя. Верните прежний бакет и добавьте новый в приложении."
  if [[ -n "$bucket" ]];then external=1;fi
 elif [[ -s "$state/bases" ]] || docker volume inspect arca-vault >/dev/null 2>&1;then
  fail "Отсутствует прежний том arca-state. Сначала восстановите его из резервной копии."
 fi
 IFS=, read -ra dbs <<< "$databases"
 seen=,
 for d in "${dbs[@]}";do
  [[ "$d" != arca_test_* && ${#d} -le 63 && "$seen" != *",$d,"* && "$d" != all && "$d" != replication && "$d" != sameuser && "$d" != samerole && "$d" != samegroup ]] || fail "Недопустимое имя или повтор $d"
  seen="$seen$d,"
  [[ $(sql "$d" -c 'select current_database()') == "$d" ]] || fail "Нет базы $d"
 done
 if [[ -f "$state/bases" && "$(cat "$state/bases")" != "$databases" ]];then fail "Для смены списка баз сначала выполните откат";fi
 if [[ -n "$role" ]];then
  for d in "${dbs[@]}";do readable "$d" || printf 'После подтверждения мастер обновит права на существующие объекты public.\n';done
 fi
 if ((ssh));then
  if [[ -z "$key" ]];then ((yes==0)) || fail "Укажите --key";ask "Путь к открытому ключу клиента Ed25519";key=$REPLY;fi
  [[ -f "$key" && $(awk 'END{print NR}' "$key") == 1 ]] || fail "Нужна одна строка открытого ключа"
  read -r algo pub _ < "$key" || [[ -n "$pub" ]]
  [[ "$algo" == ssh-ed25519 && "$pub" =~ ^[A-Za-z0-9+/]+=*$ ]] || fail "Нужен открытый ключ Ed25519"
  ssh-keygen -lf "$key" | awk '{print "Ключ клиента", $2}'
  if [[ ! -f "$state/ssh" ]];then
   if id arca >/dev/null 2>&1 || [[ -e /home/arca || -e /usr/local/sbin/arca-rpc || -e /etc/sudoers.d/arca ]];then fail "Имя arca или путь SSH уже занят";fi
  fi
 fi
 printf 'План для %s, базы %s\n' "$db" "$databases"
 printf 'Добавится отдельная внутренняя сеть arca-link. Исходный Compose, том и подключение приложения остаются на месте.\n'
 printf 'Роль arca_worker получит чтение таблиц и последовательностей public и право создавать тестовые базы.\n'
 printf 'В pg_hba.conf разрешим из сети агента только arca_worker. Перезапуск PostgreSQL не нужен.\n'
 printf 'Агент перезапустится. Дождитесь окончания его текущих задач. Простой приложения не планируется.\n'
 if ((ssh));then printf 'Вход arca будет ограничен одной командой. Переданные ранее ключи этого пользователя заменяются.\n';fi
 if ((external));then
  printf 'Только агент получит внешний маршрут arca-cloud для S3. Порты не публикуются.\n'
  if [[ -n "$bucket" ]];then printf 'Настроен основной бакет Яндекса. Проверьте правила хранения в клиенте.\n'
  else printf 'Бакет не задан. Подключить облачное хранилище можно в приложении.\n';fi
 else
  printf 'Только внутренняя сеть. Для последующего подключения S3 в клиенте повторите установку с --allow-cloud.\n'
 fi
 if [[ -n "$endpoints" ]];then printf 'Дополнительные адреса S3 для клиента: %s\n' "$endpoints";fi
 if ((keep));then printf 'ВНИМАНИЕ. Для каждой базы в каждом месте хранения останется не менее %s более свежих проверенных копий. Лишние архивы будут удалены.\n' "$keep";fi
fi
if ((yes==0));then ask "Применить изменения? Напишите да";[[ "$REPLY" == да ]] || { echo "Отменено без изменений.";exit 0; };fi
mkdir -p "$state"
printf '%s\n' "$db" > "$state/owned"
sql postgres -c 'select system_identifier from pg_control_system()' > "$state/cluster"
[[ "$(role_id)" == "$role" ]] || fail "Роль изменилась. Операция отменена."
if [[ -n "$role" ]];then save_role "$role";fi
label="arca.owner=arca-install-$db"
replace_hba(){
 # Меняем только собственную секцию, сохраняя все прочие правила и права файла.
 docker exec -i -u postgres "$db" sh -eu -c '
  file=$1
  tmp=$(mktemp "$file.XXXXXX")
  trap "rm -f -- \"$tmp\"" EXIT
  cat >"$tmp"
  sed "/^# ARCA BEGIN$/,/^# ARCA END$/d" "$file" >>"$tmp"
  chmod 600 "$tmp"
  mv "$tmp" "$file"
 ' arca "$hba"
 [[ $(sql postgres -c 'select count(*) from pg_hba_file_rules where error is not null') == 0 ]] || fail "Ошибка в pg_hba.conf. Проверьте правила и выполните откат"
 [[ $(sql postgres -c 'select pg_reload_conf()') == t ]] || fail "Ошибка перечитывания конфигурации"
}
# При нехватке подсетей сохраняем прежнее подключение и роль без изменений.
if ((!rollback && external)) && ! docker network inspect arca-cloud >/dev/null 2>&1;then
 docker network create --label "$label" arca-cloud >/dev/null || fail "Не удалось создать arca-cloud. Сверьте доступные подсети Docker. Агент не остановлен."
fi
if docker container inspect arca-agent >/dev/null 2>&1;then
 docker stop -t 15 arca-agent >/dev/null
 docker rm -v arca-agent >/dev/null
fi
if ((rollback));then
 if [[ -f "$state/ssh" ]];then
  rm -f /etc/sudoers.d/arca /usr/local/sbin/arca-rpc /home/arca/.ssh/authorized_keys
  if id arca >/dev/null 2>&1;then userdel arca;fi
  rmdir /home/arca/.ssh /home/arca 2>/dev/null || :
  rm -f "$state/ssh"
 fi
 if [[ -f "$state/role" ]];then
  sql postgres -c "ALTER ROLE arca_worker NOLOGIN NOCREATEDB PASSWORD NULL"
  if [[ -f "$state/bases" ]];then
   IFS=, read -ra dbs < "$state/bases"
   for d in "${dbs[@]}";do
    [[ "$d" =~ ^[a-z][a-z0-9_]*$ ]] || fail "Ошибка списка баз"
    sql "$d" <<'SQL'
REVOKE SELECT ON ALL TABLES IN SCHEMA public FROM arca_worker;
REVOKE SELECT ON ALL SEQUENCES IN SCHEMA public FROM arca_worker;
REVOKE USAGE ON SCHEMA public FROM arca_worker;
REVOKE CONNECT ON DATABASE :"DBNAME" FROM arca_worker;
SQL
   done
   rm -f "$state/bases"
  fi
  echo "Роль arca_worker отключена. Владение восстановленными базами сохранено."
 fi
 if [[ -f "$state/hba" ]];then replace_hba </dev/null;rm -f "$state/hba";fi
 if docker network inspect arca-link >/dev/null 2>&1;then
  if docker inspect -f '{{json .NetworkSettings.Networks}}' "$db" |grep -q '"arca-link":';then docker network disconnect arca-link "$db";fi
  docker network rm arca-link >/dev/null
 fi
 if docker network inspect arca-cloud >/dev/null 2>&1;then docker network rm arca-cloud >/dev/null;fi
 if docker volume inspect arca-secret >/dev/null 2>&1;then docker volume rm arca-secret >/dev/null;fi
 sql postgres -c 'select 1' >/dev/null
 for saved_file in endpoints allow-cloud bucket;do
  if [[ -f "$state/$saved_file" ]];then rm "$state/$saved_file";fi
 done
 echo "Откат завершён. PostgreSQL отвечает. Тома arca-state и arca-vault сохранены."
 exit 0
fi
if ! docker network inspect arca-link >/dev/null 2>&1;then docker network create --internal --label "$label" arca-link >/dev/null;fi
if ! docker inspect -f '{{json .NetworkSettings.Networks}}' "$db"|grep -q '"arca-link":';then docker network connect arca-link "$db";fi
subnet=$(docker network inspect -f '{{(index .IPAM.Config 0).Subnet}}' arca-link)
[[ "$subnet" =~ ^[0-9.]+/[0-9]+$ ]] || fail "Не удалось определить подсеть"
if [[ ! -f "$state/hba" ]];then
 docker exec -u postgres "$db" cat "$hba" > "$state/pg_hba.before"
 if grep -q '^# ARCA ' "$state/pg_hba.before";then fail "Обнаружена другая конфигурация ARCA";fi
 touch "$state/hba"
fi
replace_hba <<RULES
# ARCA BEGIN
local all arca_worker reject
host $databases,/^arca_test_[a-z0-9_]+$ arca_worker $subnet scram-sha-256
host all arca_worker all reject
host all all $subnet reject
# ARCA END
RULES
if [[ -z "$role" ]];then
 sql postgres -c "CREATE ROLE arca_worker NOLOGIN"
 role=$(role_id)
 save_role "$role"
fi
printf '%s\n' "$databases" > "$state/bases"
for d in "${dbs[@]}";do
 sql "$d" <<'SQL'
GRANT CONNECT ON DATABASE :"DBNAME" TO arca_worker;
GRANT USAGE ON SCHEMA public TO arca_worker;
GRANT SELECT ON ALL TABLES IN SCHEMA public TO arca_worker;
GRANT SELECT ON ALL SEQUENCES IN SCHEMA public TO arca_worker;
SQL
done
for v in arca-state arca-secret arca-vault;do
 if ! docker volume inspect "$v" >/dev/null 2>&1;then docker volume create --label "$label" "$v" >/dev/null;fi
done
# Пароль передаётся потоками, в аргументы программ не попадает.
pw=$(openssl rand -hex 32)
printf '%s\n' "$pw" | docker run --rm -i --network none --user root -v arca-secret:/secret --entrypoint sh "$image" -eu -c 'umask 077;cat >/secret/pass;chown 70:70 /secret/pass'
printf '%s\n%s\n' "$pw" "$pw" | docker exec -i -u postgres -e PGOPTIONS='-c password_encryption=scram-sha-256' "$db" psql -Xq -U postgres -d postgres -v ON_ERROR_STOP=1 -c '\password arca_worker' 2>/dev/null || fail "Не удалось задать пароль PostgreSQL"
unset pw
sql postgres -c 'ALTER ROLE arca_worker LOGIN CREATEDB'
flags=(--network arca-link --restart unless-stopped --cap-drop=ALL --security-opt=no-new-privileges --label "$label"
 -v arca-state:/data -v arca-vault:/vault -e ARCA_VAULT=/vault -v arca-secret:/run/arca:ro -e PGHOST="$db" -e PGUSER=arca_worker -e PGPASSWORD_FILE=/run/arca/pass
 -e ARCA_DATABASES="$databases" -e ARCA_KEEP="$keep" -e ARCA_BUCKET="$bucket" -e ARCA_ENDPOINTS="$endpoints")
docker create --name arca-agent "${flags[@]}" "$image" >/dev/null
if ((external));then docker network connect arca-cloud arca-agent;fi
node_hook reconnect
docker start arca-agent >/dev/null
for d in "${dbs[@]}";do
 readable "$d" || fail "Проверьте права роли arca_worker"
 docker exec arca-agent sh -ec 'export PGPASSWORD="$(cat "$PGPASSWORD_FILE")";pg_dump -w -Fc --schema-only -d "$1" >/dev/null' check "$d"
 printf 'Проверено чтение схемы %s\n' "$d"
done
printf '{"op":"status"}\n'|docker exec -i arca-agent /arca rpc >/dev/null
node_hook check
printf '%s\n' "$endpoints" > "$state/endpoints.new"
mv "$state/endpoints.new" "$state/endpoints"
printf '%s\n' "$allow_cloud" > "$state/allow-cloud.new"
mv "$state/allow-cloud.new" "$state/allow-cloud"
printf '%s\n' "$bucket" > "$state/bucket.new"
mv "$state/bucket.new" "$state/bucket"
if ((ssh));then
 if [[ ! -f "$state/ssh" ]];then
  useradd --no-create-home --home-dir /home/arca --shell /bin/sh arca
  id -u arca > "$state/ssh"
 fi
 install -d -o root -g root -m 755 /home/arca /home/arca/.ssh
 cat > "$state/rpc" <<'WRAP'
#!/bin/sh
set -eu
[ "$#" = 0 ] || exit 1
exec /usr/bin/docker exec -i arca-agent /arca rpc
WRAP
 install -o root -g root -m 755 "$state/rpc" /usr/local/sbin/arca-rpc
 printf '%s\n' 'arca ALL=(root) NOPASSWD: /usr/local/sbin/arca-rpc ""' > "$state/sudo"
 visudo -cf "$state/sudo" >/dev/null
 install -o root -g root -m 440 "$state/sudo" /etc/sudoers.d/arca
 printf 'restrict,command="/usr/bin/sudo -n /usr/local/sbin/arca-rpc" ssh-ed25519 %s\n' "$pub" > "$state/authorized_keys"
 install -o root -g root -m 644 "$state/authorized_keys" /home/arca/.ssh/authorized_keys
 printf '{"op":"status"}\n' | sudo -u arca /usr/bin/sudo -n /usr/local/sbin/arca-rpc >/dev/null
 echo "Команда arca разрешена через SSH. Сверьте отпечаток хоста отдельно."
fi
echo "Агент отвечает. Выполните копирование и пробное восстановление в отдельную базу."
