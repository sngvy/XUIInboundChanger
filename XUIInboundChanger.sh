#!/bin/bash
# Главное меню: только при интерактивном запуске без аргументов.
if [[ $# == 0 && -t 0 ]]; then
    if [[ -t 1 && ${TERM:-dumb} != dumb && -z ${NO_COLOR+x} ]]; then
        printf '\033[1;36m%s\n%s\033[0m\n%s\n\033[1;36m%s\033[0m\n\n' '━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━' 'XUIInboundChanger' 'Безопасное изменение ID инбаундов 3X-UI' '━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━'
    else
        printf '%s\n' '━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━' 'XUIInboundChanger' 'Безопасное изменение ID инбаундов 3X-UI' '━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━' ''
    fi
    printf '%s\n' '  1. Изменить ID инбаунда' '  2. Удалить локальные данные' '  0. Выход'
    read -r -p 'Выберите действие [0–2]: ' _ui_action || exit 1
    case "$_ui_action" in 1) ;; 2) set -- --uninstall ;; 0) exit 0 ;; *) printf '[ERROR] Неверный выбор.\n' >&2; exit 2 ;; esac
    unset _ui_action
fi
# Инструмент безопасного изменения ID инбаундов 3X-UI.
set -euo pipefail
if [[ $EUID -ne 0 ]]; then echo 'Ошибка: запустите от имени root.' >&2; exit 1; fi
if ! command -v python3 >/dev/null 2>&1 && [[ $# == 0 ]]; then
    printf '[INFO] Установка Python 3...\n'
    if command -v apt-get >/dev/null; then
        DEBIAN_FRONTEND=noninteractive apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends python3 || exit 1
    elif command -v dnf >/dev/null; then dnf -y install python3 || exit 1
    else printf '[ERROR] Установите Python 3 штатным способом.\n' >&2; exit 1; fi
fi
if ! command -v python3 >/dev/null 2>&1 || ! python3 -c 'import sqlite3,sys; assert sys.version_info >= (3, 8)' >/dev/null 2>&1; then
    echo 'Требуется Python 3.8+ со стандартным модулем sqlite3 (Ubuntu/Debian: apt install python3).' >&2
    exit 1
fi
exec python3 -c "$(cat <<'PYTHON_CORE'
import argparse
import collections
import contextlib
import datetime
import fcntl
import hashlib
import json
import os
import pathlib
import re
import signal
import sqlite3
import stat
import subprocess
import sys
import tempfile
import time

MAX_ID = 2**63 - 1
DB = pathlib.Path('/etc/x-ui/x-ui.db')
BACKUPS = pathlib.Path('/var/backups/xui-inbound-id')
MODES = {'swap': 'Обмен ID', 'range': 'Сдвиг диапазона', 'legacy': 'Исходный алгоритм'}

class SafeError(Exception):
    pass

def require(condition, message):
    if not condition:
        raise SafeError(message)

def q(name):
    return '"' + name.replace('"', '""') + '"'

def now():
    return datetime.datetime.now(datetime.timezone.utc).isoformat()

def parse_id(value):
    require(re.fullmatch(r'[0-9]{1,19}', value) is not None, 'ID должен быть положительным целым числом.')
    result = int(value)
    require(0 < result <= MAX_ID, 'ID вне диапазона SQLite INTEGER.')
    return result

def connect(path, timeout=60, readonly=False):
    c = sqlite3.connect(path.as_uri() + ('?mode=ro' if readonly else '?mode=rw'), uri=True,
                        timeout=timeout, isolation_level=None)
    c.execute('PRAGMA busy_timeout=' + str(timeout * 1000))
    if readonly:
        c.execute('PRAGMA query_only=ON')
    else:
        c.execute('PRAGMA foreign_keys=OFF')
        c.execute('PRAGMA synchronous=FULL')
    return c

def check_db(c, label):
    require(c.execute('PRAGMA integrity_check').fetchall() == [('ok',)], f'{label}: integrity_check не пройден.')
    errors = c.execute('PRAGMA foreign_key_check').fetchmany(5)
    require(not errors, f'{label}: имеются нарушения внешних ключей (таблицы: {", ".join(sorted({str(r[0]) for r in errors}))}).')

def schema(c):
    entries = c.execute("SELECT type,name,tbl_name,sql FROM sqlite_master WHERE name NOT LIKE 'sqlite_%' ORDER BY type,name").fetchall()
    tables = {}
    for kind, name, table, sql in entries:
        if kind == 'table':
            require(not re.match(r'^CREATE\s+VIRTUAL\s+TABLE', sql or '', re.I), f'Виртуальная таблица {name}: структура не поддерживается.')
            tables[name] = c.execute(f'PRAGMA table_xinfo({q(name)})').fetchall()
    require('inbounds' in tables, 'Таблица inbounds отсутствует.')
    cols = {t: {r[1]: r for r in rows} for t, rows in tables.items()}
    idcol = cols['inbounds'].get('id')
    require(idcol and idcol[2].upper() == 'INTEGER' and idcol[5] == 1 and sum(bool(r[5]) for r in tables['inbounds']) == 1,
            'Неизвестный первичный ключ inbounds.')
    refs = {('inbounds', 'id')}
    # Стандартные поля GORM и явно объявленные внешние ключи.
    for t, rows in tables.items():
        for r in rows:
            if r[1].lower().replace('_', '') == 'inboundid':
                refs.add((t, r[1]))
    fks = []
    names = {t.lower(): t for t in tables}
    for t in tables:
        for fk in c.execute(f'PRAGMA foreign_key_list({q(t)})'):
            parent = names.get(fk[2].lower())
            require(parent is not None, f'Неизвестная целевая таблица внешнего ключа: {t}.')
            child_col = fk[3]
            parent_col = fk[4]
            if parent_col is None:
                pk = sorted((r[5], r[1]) for r in tables[parent] if r[5])
                require(fk[1] < len(pk), f'Неизвестный первичный ключ {parent}.')
                parent_col = pk[fk[1]][1]
            parent_col = next((v for v in cols[parent] if v.lower() == parent_col.lower()), parent_col)
            child_col = next((v for v in cols[t] if v.lower() == child_col.lower()), child_col)
            fks.append(((t, child_col), (parent, parent_col)))
    # Распространяем соответствие по явным внешним ключам, включая составные.
    changed = True
    while changed:
        previous = len(refs)
        refs.update(child for child, parent in fks if parent in refs)
        changed = len(refs) != previous
    for child, parent in fks:
        require(child not in refs or parent in refs, f'Противоречивая связь {child[0]}.{child[1]} -> {parent[0]}.{parent[1]}.')
    for t, rows in tables.items():
        for r in rows:
            name = r[1].lower().replace('_', '')
            if 'inbound' in name and ('id' in name or name.endswith('inbound')) and (t, r[1]) not in refs:
                raise SafeError(f'Неоднозначное ссылочное поле {t}.{r[1]}; необходим ручной анализ схемы.')
    grouped = collections.defaultdict(list)
    for t, col in sorted(refs):
        r = cols[t].get(col)
        require(r and 'INT' in r[2].upper() and not r[6], f'Неподдерживаемый тип ссылки {t}.{col}.')
        grouped[t].append(col)
    for t in grouped:
        require(not any(r[6] for r in tables[t]), f'Вычисляемые/скрытые столбцы в {t}: требуется ручной анализ.')
    for kind, name, table, sql in entries:
        require(kind != 'trigger' or table not in grouped, f'Триггер {name} на изменяемой таблице {table}: требуется ручной анализ.')
    return entries, tables, dict(grouped)

def mapping(ids, old, new, mode):
    require(old in ids, f'Инбаунд {old} не существует.')
    require(old != new, 'Старый и новый ID совпадают.')
    result = {old: new}
    if new in ids:
        if mode == 'swap':
            result[new] = old
        elif mode == 'range':
            for i in ids:
                if new <= i < old:
                    result[i] = i+1
                elif old < i <= new:
                    result[i] = i-1
        elif mode == 'legacy':
            for i in ids:
                if new <= i < old or old < new <= i:
                    result[i] = i+1
        else:
            raise SafeError('Выберите режим для занятого ID.')
    final = [result.get(i, i) for i in ids]
    require(all(0 < i <= MAX_ID for i in final) and len(set(final)) == len(ids), 'Сдвиг приводит к конфликту или переполнению ID.')
    return result

def describe(c, old, new, mode):
    entries, tables, refs = schema(c)
    ids = {r[0] for r in c.execute('SELECT id FROM inbounds')}
    require(all(type(i) is int and 0 < i <= MAX_ID for i in ids), 'В базе есть нестандартные ID инбаундов.')
    m = mapping(ids, old, new, mode)
    # Сирота с ID, который станет занятым, не должна неожиданно привязаться к инбаунду.
    new_only = set(m.values()) - ids
    used = set(ids) | set(m.values())
    counts = {}
    orphans = {}
    for t, cs in refs.items():
        for col in cs:
            counts[(t,col)] = 0
            orphans[(t,col)] = 0
            for value, n in c.execute(f'SELECT {q(col)}, COUNT(*) FROM {q(t)} GROUP BY {q(col)}'):
                if value is None:
                    continue
                require(type(value) is int, f'Нецелочисленная ссылка {t}.{col}.')
                used.add(value)
                if value in m:
                    counts[(t,col)] += n
                if value not in ids:
                    orphans[(t,col)] += n
                    require(value not in new_only, f'ID {value} уже используется осиротевшими ссылками в {t}.{col}.')
    # Временные ID не пересекаются даже с осиротевшими ссылками. Не увеличиваем sqlite_sequence временными ID.
    temp = {}
    candidate = max(used, default=0)+1
    if candidate + len(m)-1 > MAX_ID:
        candidate = 1
    for i in sorted(m):
        while candidate in used and candidate <= MAX_ID:
            candidate += 1
        require(candidate <= MAX_ID, 'Нет свободных промежуточных ID.')
        temp[i] = candidate
        used.add(candidate)
        candidate += 1
    return entries, tables, refs, m, temp, counts, orphans

def signature(plan):
    entries,tables,refs,m,temp,counts,orphans=plan
    return entries, refs, m, counts, orphans

def print_plan(plan):
    _,_,refs,m,_,counts,orphans=plan
    print('\nИзменение ID:')
    for a,b in sorted(m.items()):
        print(f'  {a} -> {b}')
    print('Связанные поля (число изменяемых ссылок):')
    for t, cs in refs.items():
        for col in cs:
            print(f'  {t}.{col}: {counts[t,col]}' + (f' (существующих сирот: {orphans[t,col]}, не затрагиваются)' if orphans[t,col] else ''))
    print('Настройки внешних приложений, JSON-ссылки, теги и порты автоматически не меняются.')

def row_hash(row):
    h=hashlib.sha256()
    for v in row:
        if v is None:
            data=b'N'
        elif isinstance(v, bytes):
            data=b'B'+v
        elif isinstance(v, str):
            data=b'T'+v.encode('utf-8','surrogatepass')
        elif isinstance(v,int):
            data=b'I'+str(v).encode()
        elif isinstance(v,float):
            data=b'F'+v.hex().encode()
        else:
            raise SafeError('Неизвестный тип SQLite.')
        h.update(len(data).to_bytes(8,'big')); h.update(data)
    return h.digest()

def fingerprint(c, table, cols, mapped, m):
    indices = [cols.index(col) for col in mapped]
    counter=collections.Counter()
    for row in c.execute('SELECT '+','.join(map(q,cols))+' FROM '+q(table)):
        row=list(row)
        for j in indices:
            row[j]=m.get(row[j],row[j])
        counter[row_hash(row)] += 1
    return counter

def apply(c, plan):
    entries,tables,refs,m,temp,counts,_=plan
    expected={}
    for t,cs in refs.items():
        cols=[r[1] for r in tables[t]]
        expected[t]=(cols,fingerprint(c,t,cols,cs,m))
    sequence = c.execute("SELECT 1 FROM sqlite_master WHERE name='sqlite_sequence'").fetchone()
    seq = c.execute("SELECT seq FROM sqlite_sequence WHERE name='inbounds'").fetchall() if sequence else []
    require(len(seq)<=1 and (not seq or type(seq[0][0]) is int), 'Некорректный sqlite_sequence.')
    # Две фазы внутри одной транзакции. Только UPDATE; никаких DELETE/INSERT инбаундов.
    for moves in (temp, {temp[a]:b for a,b in m.items()}):
        for t, cs in refs.items():
            for col in cs:
                for a,b in moves.items():
                    c.execute(f'UPDATE OR ABORT {q(t)} SET {q(col)}=? WHERE {q(col)}=?',(b,a))
    if sequence and (seq or any(t=='inbounds' and sql and re.search(r'\bAUTOINCREMENT\b',sql,re.I) for kind,name,t,sql in entries if kind=='table')):
        finalmax=c.execute('SELECT MAX(id) FROM inbounds').fetchone()[0]
        finalseq=max(finalmax,seq[0][0] if seq else 0)
        if seq:
            c.execute("UPDATE sqlite_sequence SET seq=? WHERE name='inbounds'",(finalseq,))
        else:
            c.execute("INSERT INTO sqlite_sequence(name,seq) VALUES('inbounds',?)",(finalseq,))
    for t,(cols,want) in expected.items():
        require(fingerprint(c,t,cols,[],{})==want, f'Содержимое или связи таблицы {t} не соответствуют плану.')
    check_db(c,'После изменения')

def secure_path(path, directory=False):
    st=path.lstat()
    require((stat.S_ISDIR(st.st_mode) if directory else stat.S_ISREG(st.st_mode)) and st.st_uid==0 and not (st.st_mode&0o022) and (directory or st.st_nlink==1), f'Небезопасный путь: {path}')

def check_sidecars(path):
    for suffix in ('-wal','-shm','-journal'):
        p=pathlib.Path(str(path)+suffix)
        if p.exists() or p.is_symlink(): secure_path(p)

def backup(path, dest, timeout):
    fd=os.open(dest,os.O_CREAT|os.O_EXCL|os.O_WRONLY|os.O_NOFOLLOW,0o600); os.close(fd)
    deadline=time.monotonic()+max(180,timeout*2)
    def progress(status,remaining,total):
        require(time.monotonic()<deadline,'Превышено время создания резервной копии.')
    with contextlib.closing(connect(path,timeout,True)) as src, contextlib.closing(sqlite3.connect(dest)) as dst:
        src.backup(dst,pages=256,progress=progress,sleep=.1)
        check_db(dst,'Резервная копия')
    with dest.open('rb') as f: os.fsync(f.fileno())
    fd=os.open(dest.parent,os.O_DIRECTORY|os.O_RDONLY); os.fsync(fd); os.close(fd)

def systemctl(*args, check=True):
    p=subprocess.run(['systemctl',*args],text=True,stdout=subprocess.PIPE,stderr=subprocess.PIPE,timeout=120)
    if check and p.returncode:
        raise SafeError(f'systemctl {" ".join(args)}: {p.stderr.strip()}')
    return p

def service_state(name):
    p=systemctl('show',name,'--property=LoadState,ActiveState',check=False)
    vals=dict(line.split('=',1) for line in p.stdout.splitlines() if '=' in line)
    require('LoadState' in vals and 'ActiveState' in vals, f'Не удалось определить состояние {name}.')
    return vals['LoadState'],vals['ActiveState']

def service_plan(extra):
    active=[]
    for name in dict.fromkeys(['subpage-server.service',*extra,'x-ui.service']):
        require(re.fullmatch(r'[A-Za-z0-9_.@:-]+\.service',name), 'Некорректное имя службы: '+name)
        load,state=service_state(name)
        if load=='not-found' and name=='subpage-server.service' and name not in extra: continue
        require(load=='loaded' and state in ('active','inactive'), f'Служба {name}: состояние {load}/{state}, операция отменена.')
        if state=='active': active.append(name)
    return active

def other_openers(path):
    targets=set()
    for p in (path,pathlib.Path(str(path)+'-wal'),pathlib.Path(str(path)+'-shm')):
        try:
            st=p.stat(); targets.add((st.st_dev,st.st_ino))
        except FileNotFoundError: pass
    owners=set()
    for p in pathlib.Path('/proc').iterdir():
        if not p.name.isdigit() or int(p.name)==os.getpid(): continue
        try:
            for fd in (p/'fd').iterdir():
                try:
                    st=fd.stat()
                    if (st.st_dev,st.st_ino) in targets:
                        owners.add(p.name); break
                except (FileNotFoundError,ProcessLookupError,PermissionError): pass
        except (FileNotFoundError,ProcessLookupError,PermissionError): pass
    return sorted(owners)

def write_report(dest, plan, db, status):
    data={'time':now(),'database':str(db),'status':status,'mapping':plan[3], 'columns':plan[2]}
    fd,tmp=tempfile.mkstemp(prefix='mapping.',suffix='.tmp',dir=dest.parent)
    with os.fdopen(fd,'w') as f:
        json.dump(data,f,ensure_ascii=False,indent=2); f.write('\n'); f.flush(); os.fsync(f.fileno())
    os.replace(tmp,dest)
    journal_sync(dest.parent)

def journal_sync(path):
    fd=os.open(path,os.O_DIRECTORY|os.O_RDONLY|os.O_NOFOLLOW)
    try: os.fsync(fd)
    finally: os.close(fd)


def journal_create(active):
    for parent in BACKUPS.parents: secure_path(parent,True)
    if not os.path.lexists(BACKUPS): BACKUPS.mkdir(mode=0o700)
    secure_path(BACKUPS,True)
    d=pathlib.Path(tempfile.mkdtemp(prefix=datetime.datetime.now().strftime('%Y%m%d-%H%M%S-'),dir=BACKUPS))
    with (d/'services.json').open('x') as f:
        json.dump({'services':active,'database':str(DB)},f,ensure_ascii=False)
        f.write('\n'); f.flush(); os.fsync(f.fileno())
    journal_sync(d); journal_sync(BACKUPS)
    return d


def ui_status(level,message,stream=None):
    if stream is None: stream=sys.stdout
    colors={'INFO':'36','OK':'32','WARN':'33','ERROR':'31'}
    colored=stream.isatty() and os.environ.get('TERM','dumb')!='dumb' and 'NO_COLOR' not in os.environ
    prefix=f'\033[1;{colors[level]}m[{level}]\033[0m' if colored else f'[{level}]'
    print(f'{prefix} {message}',file=stream,flush=True)


def purge_backups():
    import shutil
    if not BACKUPS.exists() and not BACKUPS.is_symlink():
        ui_status('INFO','Резервных копий инструмента нет.'); return
    for parent in BACKUPS.parents: secure_path(parent,True)
    secure_path(BACKUPS,True)
    import re
    mounts={pathlib.Path(re.sub(r'\\([0-7]{3})',lambda m:chr(int(m[1],8)),row.split()[4])) for row in pathlib.Path('/proc/self/mountinfo').read_text().splitlines()}
    for p in mounts:
        require(p!=BACKUPS and BACKUPS not in p.parents,f'Точка монтирования: {p}')
    for root,dirs,files in os.walk(BACKUPS,followlinks=False):
        for d in [pathlib.Path(root),*(pathlib.Path(root)/x for x in dirs)]:
            secure_path(d,True)
            require(not os.path.ismount(d),f'Точка монтирования: {d}')
        for f in files: secure_path(pathlib.Path(root)/f)
    ui_status('WARN',f'Все копии базы и таблицы соответствия в {BACKUPS} будут безвозвратно удалены. Рабочая БД 3X-UI не изменяется.')
    if input('Подтвердите удаление [y/N]: ').strip().lower()!='y': return
    shutil.rmtree(BACKUPS)
    ui_status('OK','Локальные копии и отчёты инструмента удалены.')


def main():
    p=argparse.ArgumentParser(prog='XUIInboundIDChanger.sh',description='Безопасное изменение ID инбаундов 3X-UI')
    p.add_argument('--uninstall',action='store_true',help='Удалить только локальные копии и отчёты инструмента')
    p.add_argument('--old',type=parse_id); p.add_argument('--new',type=parse_id)
    p.add_argument('--mode',choices=MODES); p.add_argument('--dry-run',action='store_true')
    p.add_argument('--service',action='append',default=[],help='Дополнительная служба systemd, работающая с БД (можно повторять)')
    p.add_argument('--timeout',type=int,default=60,help='Ожидание SQLite в секундах (1–600)')
    args=p.parse_args()
    require(os.geteuid()==0,'Запустите от имени root.')
    require(1<=args.timeout<=600,'Таймаут должен быть 1–600 секунд.')
    if not args.uninstall:
        secure_path(DB.parent,True); secure_path(DB); check_sidecars(DB)
    else:
        require(sys.argv[1:]==['--uninstall'],'Не сочетайте --uninstall с изменением ID.')
    # Общая блокировка только экземпляров этого инструмента. SQLite блокирует остальных писателей.
    fd=os.open('/run/xui-inbound-id.lock',os.O_CREAT|os.O_NOFOLLOW|os.O_RDWR,0o600)
    try:
        st=os.fstat(fd)
        require(stat.S_ISREG(st.st_mode) and st.st_uid==0 and st.st_nlink==1 and not st.st_mode&0o077,'Небезопасный файл блокировки.')
        try: fcntl.flock(fd,fcntl.LOCK_EX|fcntl.LOCK_NB)
        except BlockingIOError: raise SafeError('Другой экземпляр уже работает.')
        if args.uninstall: purge_backups()
        else: execute_main(args)
    finally:
        os.close(fd)

def execute_main(args):
    ui_color = sys.stdout.isatty() and os.environ.get('TERM', 'dumb') != 'dumb' and 'NO_COLOR' not in os.environ
    ui_cyan = '\033[1;36m' if ui_color else ''
    ui_reset = '\033[0m' if ui_color else ''
    print(f'{ui_cyan}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━\nXUIInboundChanger{ui_reset}\nБезопасное изменение ID инбаундов 3X-UI\n{ui_cyan}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━{ui_reset}\n', flush=True)
    old=args.old if args.old is not None else parse_id(input('Текущий ID инбаунда: ').strip())
    new=args.new if args.new is not None else parse_id(input('Новый ID инбаунда: ').strip())
    mode=args.mode
    with contextlib.closing(connect(DB,args.timeout,True)) as c:
        c.execute('BEGIN')
        busy=c.execute('SELECT 1 FROM inbounds WHERE id=?',(new,)).fetchone()
        if busy and mode is None and old!=new:
            print('Новый ID занят: 1) Обмен ID; 2) Сдвиг диапазона; 3) Исходный алгоритм')
            choice=input('Режим [1/2/3]: ').strip()
            require(choice in ('1','2','3'),'Неверный режим.')
            mode={'1':'swap','2':'range','3':'legacy'}[choice]
        plan=describe(c,old,new,mode or 'range')
    print_plan(plan)
    if args.dry_run:
        print('Dry-run: база и службы не изменены.'); return
    active=service_plan([n if n.endswith('.service') else n+'.service' for n in args.service])
    print('Будут остановлены и затем запущены: '+(', '.join(active) or 'нет активных служб'))
    print('При наличии внешних ссылок (Snowy Services и др.) остановите соответствующие операции и обновите ID вручную.')
    require(input('Подтвердите изменение ID (y/N): ').strip().lower()=='y','Отменено.')
    stopped=[]; committed=False; run_dir=journal_create(active); c=None; error=None; restart_errors=[]
    try:
        for name in active:
            stopped.append(name)
            systemctl('stop',name)
            require(service_state(name)[1]=='inactive',f'{name} не остановлена.')
        secure_path(DB); check_sidecars(DB)
        openers=other_openers(DB)
        require(not openers,'База ещё открыта другими процессами (PID: '+', '.join(openers)+'). Остановите их и повторите.')
        c=connect(DB,args.timeout)
        c.execute('BEGIN IMMEDIATE')
        check_db(c,'Исходная база')
        actual=describe(c,old,new,mode or 'range')
        require(signature(actual)==signature(plan),'Схема или план изменились после просмотра; повторите операцию.')
        # Пока удерживается RESERVED/WAL write lock, другой писатель не может изменить исходный снимок.
        secure_path(BACKUPS,True); secure_path(run_dir,True)
        print('Создание резервной копии SQLite... ',flush=True)
        backup(DB,run_dir/'x-ui.db',args.timeout)
        write_report(run_dir/'mapping.json',actual,DB,'prepared')
        print('Резервная копия: '+str(run_dir/'x-ui.db'),flush=True)
        apply(c,actual)
        # Не допускаем прерывания между успешным COMMIT и фиксацией его результата.
        mask=signal.pthread_sigmask(signal.SIG_BLOCK,{signal.SIGINT,signal.SIGTERM})
        try:
            c.execute('COMMIT'); committed=True
            write_report(run_dir/'mapping.json',actual,DB,'committed')
        finally:
            signal.pthread_sigmask(signal.SIG_SETMASK,mask)
    except BaseException as e:
        error=e
        if c is not None and c.in_transaction:
            try: c.execute('ROLLBACK')
            except sqlite3.Error as rollback_error: print('Ошибка ROLLBACK: '+str(rollback_error),file=sys.stderr)
        if run_dir is not None and not committed:
            if (run_dir/'mapping.json').exists():
                try: write_report(run_dir/'mapping.json',actual,DB,'rolled_back')
                except OSError as report_error: print('Ошибка записи статуса: '+str(report_error),file=sys.stderr)
            print('Операция не зафиксирована. Резервные файлы: '+str(run_dir),file=sys.stderr)
    finally:
        if c is not None: c.close()
        # Не прерываем восстановление служб повторным SIGINT/SIGTERM.
        for sig in (signal.SIGINT,signal.SIGTERM): signal.signal(sig,signal.SIG_IGN)
        for name in reversed(stopped):
            try:
                systemctl('start',name)
                require(service_state(name)[1]=='active',f'{name} не активна после запуска.')
            except Exception as e: restart_errors.append(str(e))
    if committed:
        print('Изменения базы зафиксированы. Таблица соответствия: '+str(run_dir/'mapping.json'))
    if restart_errors:
        print('Ошибки восстановления служб: '+'; '.join(restart_errors),file=sys.stderr)
        print('Автоматическое восстановление старой БД после COMMIT не производится: возможны новые записи.',file=sys.stderr)
    if error is not None: raise error
    require(not restart_errors,'Проверьте службы вручную.')
    ui_status('OK','Процесс завершён. Проверьте панель и внешние интеграции.')

if __name__=='__main__':
    os.umask(0o077)
    def interrupted(sig,frame): raise KeyboardInterrupt()
    signal.signal(signal.SIGTERM,interrupted)
    try:
        main()
    except (SafeError,sqlite3.Error,OSError,ValueError,subprocess.SubprocessError,EOFError,KeyboardInterrupt) as e:
        ui_status('ERROR',str(e) or 'Операция прервана.',sys.stderr)
        sys.exit(1)
PYTHON_CORE
)" "$@"
