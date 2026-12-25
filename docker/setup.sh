#!/bin/sh
set -eu
cd "$(dirname "$0")"
umask 077
export KEYS="${KEYS:-$PWD/../../.work/keys}"
mkdir -p "$KEYS"
for k in client host1 host2 host3; do
  if [ ! -f "$KEYS/$k" ]; then
    ssh-keygen -q -t ed25519 -N '' -C arca -f "$KEYS/$k"
  fi
  test -s "$KEYS/$k.pub"
done
python3 - <<'PY'
import pathlib, json, os, subprocess, tempfile
p=pathlib.Path(os.environ['KEYS']).resolve()
profiles=[]
known=[]
for i,name in enumerate(['Север','Восток','Запад'],1):
    pub=p/f'host{i}.pub'
    pin=subprocess.check_output(['ssh-keygen','-lf',pub]).decode().split()[1]
    profiles.append(dict(name=name,host='127.0.0.1',port=22430+i,user='arca',key=str(p/'client'),pin=pin))
    known.append(f'[127.0.0.1]:{22430+i} '+pub.read_text().strip())

# Повторная установка не должна менять доверенные ключи и удалять другие серверы.
config=p.parent/'profiles.json'
hosts=p/'known'
saved=json.loads(config.read_text()) if config.exists() else []
lines=hosts.read_text().splitlines() if hosts.exists() else []
for profile,line in zip(profiles,known):
    for old in saved:
        if (old['host'],old['port']) == (profile['host'],profile['port']):
            if old['pin']!=profile['pin']:
                raise SystemExit('Ключ узла изменился. Сверьте отпечаток перед заменой.')
            break
    else:
        saved.append(profile)
    entries=[v for v in lines if v.split()[:1]==line.split()[:1]]
    if any(v.split()[1:3]!=line.split()[1:3] for v in entries):
        raise SystemExit('Обнаружен другой ключ в known. Проверьте сервер.')
    if not entries:
        lines.append(line)
for dest,body in [(hosts,'\n'.join(lines)+'\n'),(config,json.dumps(saved,ensure_ascii=False,indent=2))]:
    with tempfile.NamedTemporaryFile('w',dir=dest.parent,delete=False) as tmp:
        tmp.write(body)
    os.replace(tmp.name,dest)

PY
# Для минимального стенда без RustFS можно выбрать ARCA_MINIMAL=1 до первого запуска.
if [ "${ARCA_MINIMAL:-0}" != 1 ]; then
  sh lab-keys.sh
fi
docker build -t arca-agent:dev ../agent
docker build -t arca-ssh:dev .
./lab.sh up -d

if [ -f "$KEYS/s3a-id" ]; then
  python3 lab-storage.py
fi
