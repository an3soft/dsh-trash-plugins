#!/usr/bin/env bash
# Тесты Clear-DshSessions.sh с заглушкой docker.
#
# Заглушка подменяет только вызовы docker (inspect/start/stop/ps/exec), а скан
# логов выполняет настоящий node по фикстуре DSH_HOME — поэтому проверяется и
# разбор вывода скана, и работа с файлами.
#
# Запуск: bash test/clear-sessions.test.sh

set -uo pipefail

here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
script=$here/../Clear-DshSessions.sh
work=$(mktemp -d "${TMPDIR:-/tmp}/dsh-clear-test.XXXXXX")
trap 'rm -rf -- "$work"' EXIT

pass=0
fail=0
failed_names=()

ok() {
    pass=$((pass + 1))
}

bad() {
    fail=$((fail + 1))
    failed_names+=("$1")
    printf '  FAIL: %s\n' "$1" >&2
}

assert_eq() {
    local name=$1 expected=$2 actual=$3
    if [[ $expected == "$actual" ]]; then ok; else bad "$name (ожидалось [$expected], получено [$actual])"; fi
}

assert_contains() {
    local name=$1 needle=$2 haystack=$3
    if [[ $haystack == *"$needle"* ]]; then
        ok
    else
        bad "$name (нет [$needle])"
        printf '    вывод:\n%s\n' "$haystack" >&2
    fi
}

assert_not_contains() {
    local name=$1 needle=$2 haystack=$3
    if [[ $haystack != *"$needle"* ]]; then ok; else bad "$name (лишнее [$needle])"; fi
}

assert_exists() {
    local name=$1 path=$2
    if [[ -e $path ]]; then ok; else bad "$name (нет $path)"; fi
}

assert_missing() {
    local name=$1 path=$2
    if [[ ! -e $path ]]; then ok; else bad "$name (остался $path)"; fi
}

# ---------------------------------------------------------------- заглушка docker
mkdir -p "$work/bin"
cat >"$work/bin/docker" <<'FAKE'
#!/usr/bin/env bash
# Подменяет docker: состояние контейнера — файл, exec node запускает локальный node
# с тем же DSH_HOME, что и у фикстуры.
state=$FAKE_DOCKER_STATE
name=$FAKE_DOCKER_NAME
case ${1-} in
    inspect)
        [[ ${@: -1} == "$name" ]] || { printf 'Error: No such object: %s\n' "${@: -1}" >&2; exit 1; }
        cat "$state"
        ;;
    start)
        printf 'true\n' >"$state"
        printf '%s\n' "$name"
        ;;
    stop)
        printf 'false\n' >"$state"
        printf '%s\n' "$name"
        ;;
    ps)
        [[ $(cat "$state") == true ]] && printf 'abc123  %s  dsh-container:latest\n' "$name"
        exit 0
        ;;
    exec)
        DSH_HOME=$FAKE_DSH_HOME exec node -
        ;;
    *)
        printf 'fake docker: неизвестная команда %s\n' "${1-}" >&2
        exit 1
        ;;
esac
FAKE
chmod +x "$work/bin/docker"
export PATH=$work/bin:$PATH
export FAKE_DOCKER_NAME=dsh-container
export FAKE_DOCKER_STATE=$work/container-state
printf 'true\n' >"$FAKE_DOCKER_STATE"

hash_a=$(printf 'a%.0s' {1..64})
hash_ac=$(printf 'b%.0s' {1..64})
hash_orphan=$(printf 'c%.0s' {1..64})

# ---------------------------------------------------------------- фикстура
make_fixture() {
    local home=$1
    rm -rf -- "$home"
    mkdir -p "$home/sessions/--home-node--" "$home/storages/session_projcache/sessions"

    local bucket=$home/sessions/--home-node--

    # session-A: обычная сессия в корзине, держит вложение hash_a
    mkdir -p "$bucket/session-A"
    printf '%s\n' '{"type":"session/header","version":4,"sessionId":"session-A"}' \
        "{\"type\":\"attachment\",\"attachmentId\":\"sha256:$hash_a\"}" >"$bucket/session-A/session.jsonl"

    # session-B: субагент session-A (origin=subagent), своего вложения не имеет
    mkdir -p "$bucket/session-B"
    printf '%s\n' '{"type":"session/header","version":4,"sessionId":"session-B","origin":"subagent","parentSession":"session-A"}' \
        '{"type":"message","text":"привет"}' >"$bucket/session-B/session.jsonl"

    # session-C: форк session-A (parentSession есть, origin нет) — удалять нельзя
    mkdir -p "$bucket/session-C"
    printf '%s\n' '{"type":"session/header","version":4,"sessionId":"session-C","parentSession":"session-A"}' \
        "{\"type\":\"attachment\",\"attachmentId\":\"sha256:$hash_ac\"}" >"$bucket/session-C/session.jsonl"

    # session-D: архивная, в корзине не помечена
    mkdir -p "$bucket/session-D"
    printf '%s\n' '{"type":"session/header","version":4,"sessionId":"session-D"}' >"$bucket/session-D/session.jsonl"

    # session-E: в корзине
    mkdir -p "$bucket/session-E"
    printf '%s\n' '{"type":"session/header","version":4,"sessionId":"session-E"}' >"$bucket/session-E/session.jsonl"

    # session-ORPHAN: субагент удалённого родителя
    mkdir -p "$bucket/session-ORPHAN"
    printf '%s\n' '{"type":"session/header","version":4,"sessionId":"session-ORPHAN","origin":"subagent","parentSession":"session-GONE"}' \
        >"$bucket/session-ORPHAN/session.jsonl"

    # проекционный кэш
    printf '{}' >"$home/storages/session_projcache/sessions/session-A.json"
    printf '{}' >"$home/storages/session_projcache/sessions/session-C.json"

    # хранилище вложений
    local objects=$home/attachments-home/attachments/v1/objects
    mkdir -p "$objects/${hash_a:0:2}" "$objects/${hash_ac:0:2}" "$objects/${hash_orphan:0:2}"
    printf 'A' >"$objects/${hash_a:0:2}/$hash_a"
    printf 'BB' >"$objects/${hash_ac:0:2}/$hash_ac"
    printf 'CCC' >"$objects/${hash_orphan:0:2}/$hash_orphan"

    cat >"$home/storages/workspace.json" <<JSON
{
  "unit": { "name": "workspace", "version": 2 },
  "global": {
    "initialized": true,
    "workspaceIds": ["ws-1"],
    "archivedSessionIds": ["session-A", "session-D", "session-E"],
    "pinnedSessionIds": ["session-A", "session-D"]
  },
  "tables": {
    "workspaces": {
      "ws-1": {
        "path": "/home/node",
        "title": "home",
        "createdAt": "2026-12-01T00:00:00.000Z",
        "updatedAt": "2026-12-01T00:00:00.000Z",
        "sessionIds": ["session-A", "session-C", "session-D", "session-E"]
      }
    }
  }
}
JSON

    cat >"$home/trash.json" <<'JSON'
[
  { "sessionId": "session-A", "addedAt": "2026-12-16T12:37:18.088Z" },
  { "sessionId": "session-E", "addedAt": "2026-12-16T12:37:19.088Z" }
]
JSON
}

run_script() {
    local home=$1
    shift
    FAKE_DSH_HOME=$home bash "$script" -DshHome "$home" "$@" 2>&1
}

checksum_home() {
    # стабильная подпись состояния: имена и размеры файлов + содержимое реестра
    (cd "$1" && find . -type f -printf '%p %s\n' 2>/dev/null | sort && cat storages/workspace.json trash.json 2>/dev/null)
}

section() { printf '\n== %s\n' "$1"; }

# ---------------------------------------------------------------- 1. -WhatIf ничего не меняет
section '-WhatIf'
home=$work/whatif
make_fixture "$home"
before=$(checksum_home "$home")
out=$(FAKE_DOCKER_STATE=$work/container-state run_script "$home" -ContainerName dsh-container -WhatIf)
after=$(checksum_home "$home")
assert_eq 'WhatIf: состояние не изменилось' "$before" "$after"
assert_contains 'WhatIf: строка плана' 'What if: Performing the operation' "$out"
assert_contains 'WhatIf: источник — корзина' 'Источник  : корзина' "$out"
assert_contains 'WhatIf: контейнер не опрашивается' 'в -WhatIf не опрашивается' "$out"
assert_contains 'WhatIf: вложения не сканируются' 'в -WhatIf не сканируются' "$out"
assert_contains 'WhatIf: цель A' '   - session-A' "$out"
assert_eq 'WhatIf: удалено 0' 'Готово. Удалено сессий: 0.' "$(printf '%s\n' "$out" | tail -1)"

# ---------------------------------------------------------------- 2. боевой запуск из корзины
section 'боевой запуск: корзина + субагенты'
home=$work/run
make_fixture "$home"
printf 'true\n' >"$FAKE_DOCKER_STATE"
out=$(run_script "$home" -ContainerName dsh-container)
bucket=$home/sessions/--home-node--
assert_contains 'корзина: источник' 'Источник  : корзина' "$out"
assert_contains 'корзина: скан вложений' 'Вложения  : просканировано сессий 6' "$out"
assert_contains 'корзина: субагент добавлен' 'Субагенты : к удалению добавлено 1' "$out"
assert_contains 'корзина: контейнер остановлен' 'Контейнер остановлен.' "$out"
assert_contains 'корзина: контейнер запущен' 'Контейнер запущен.' "$out"
assert_missing 'корзина: A удалена' "$bucket/session-A"
assert_missing 'корзина: E удалена' "$bucket/session-E"
assert_missing 'корзина: B (субагент A) удалена' "$bucket/session-B"
assert_exists 'корзина: D осталась' "$bucket/session-D"
assert_exists 'корзина: C (форк) осталась' "$bucket/session-C"
assert_exists 'корзина: ORPHAN остался' "$bucket/session-ORPHAN"
assert_missing 'корзина: projcache A удалён' "$home/storages/session_projcache/sessions/session-A.json"
assert_exists 'корзина: projcache C остался' "$home/storages/session_projcache/sessions/session-C.json"
assert_missing 'вложения: hash_a удалён' "$home/attachments-home/attachments/v1/objects/${hash_a:0:2}/$hash_a"
assert_exists 'вложения: hash_ac остался' "$home/attachments-home/attachments/v1/objects/${hash_ac:0:2}/$hash_ac"
assert_exists 'вложения: сирота осталась' "$home/attachments-home/attachments/v1/objects/${hash_orphan:0:2}/$hash_orphan"
assert_contains 'корзина: итог 3 сессии' 'Готово. Удалено сессий: 3.' "$out"
assert_eq 'корзина: контейнер снова запущен' 'true' "$(cat "$FAKE_DOCKER_STATE")"
assert_contains 'корзина: записи убраны' 'Корзина   : убрано записей 2, осталось 0' "$out"

ws=$home/storages/workspace.json
assert_eq 'реестр: archived без A и E' 'session-D' "$(python3 -c "import json;print(','.join(json.load(open('$ws'))['global']['archivedSessionIds']))")"
assert_eq 'реестр: pinned без A' 'session-D' "$(python3 -c "import json;print(','.join(json.load(open('$ws'))['global']['pinnedSessionIds']))")"
assert_eq 'реестр: sessionIds без A и E' 'session-C,session-D' "$(python3 -c "import json;print(','.join(json.load(open('$ws'))['tables']['workspaces']['ws-1']['sessionIds']))")"
assert_eq 'реестр: без BOM' '7b' "$(head -c1 "$ws" | od -An -tx1 | tr -d ' \n')"
assert_eq 'корзина: пустой массив' '[]' "$(python3 -c "import json;print(json.dumps(json.load(open('$home/trash.json'))))")"

# ---------------------------------------------------------------- 3. без -ContainerName боевой запуск отменяется
section 'без -ContainerName: отказ'
home=$work/nocontainer
make_fixture "$home"
before=$(checksum_home "$home")
out=$(run_script "$home" -ContainerName=)
code=$?
after=$(checksum_home "$home")
assert_eq 'отказ: код 1' '1' "$code"
assert_contains 'отказ: сообщение' 'Удаление отменено: состав субагентов неизвестен' "$out"
assert_contains 'отказ: подсказка' '-WithSubagents:$false' "$out"
assert_eq 'отказ: файлы не тронуты' "$before" "$after"

# ---------------------------------------------------------------- 4. явный отказ от субагентов
section '-WithSubagents:$false без контейнера'
home=$work/nosub
make_fixture "$home"
out=$(run_script "$home" -ContainerName= -WithSubagents:'$false')
bucket=$home/sessions/--home-node--
assert_missing 'без субагентов: A удалена' "$bucket/session-A"
assert_exists 'без субагентов: B осталась' "$bucket/session-B"
assert_contains 'без субагентов: про вложения не сканировано' 'логи не просканированы: не указан -ContainerName' "$out"

# ---------------------------------------------------------------- 5. -AllArchived
section '-AllArchived'
home=$work/allarchived
make_fixture "$home"
printf 'true\n' >"$FAKE_DOCKER_STATE"
out=$(run_script "$home" -ContainerName dsh-container -AllArchived)
bucket=$home/sessions/--home-node--
assert_contains 'архив: источник' 'весь архив (-AllArchived)' "$out"
assert_missing 'архив: A удалена' "$bucket/session-A"
assert_missing 'архив: D удалена' "$bucket/session-D"
assert_missing 'архив: E удалена' "$bucket/session-E"
assert_exists 'архив: C осталась' "$bucket/session-C"
assert_contains 'архив: итог 4' 'Готово. Удалено сессий: 4.' "$out"

# ---------------------------------------------------------------- 6. конфликт -FromTrash и -AllArchived
section 'конфликт -FromTrash и -AllArchived'
home=$work/conflict
make_fixture "$home"
out=$(run_script "$home" -FromTrash:'$true' -AllArchived 2>&1)
code=$?
assert_eq 'конфликт: код 1' '1' "$code"
assert_contains 'конфликт: сообщение' 'Укажите что-то одно' "$out"

# ---------------------------------------------------------------- 7. -SessionId
section '-SessionId явный список'
home=$work/sessionid
make_fixture "$home"
printf 'true\n' >"$FAKE_DOCKER_STATE"
out=$(run_script "$home" -ContainerName dsh-container -SessionId 'session-D,session-C')
bucket=$home/sessions/--home-node--
assert_contains 'SessionId: источник' '-SessionId (явный список)' "$out"
assert_missing 'SessionId: D удалена' "$bucket/session-D"
assert_missing 'SessionId: C удалена' "$bucket/session-C"
assert_exists 'SessionId: A осталась' "$bucket/session-A"
assert_contains 'SessionId: итог 2' 'Готово. Удалено сессий: 2.' "$out"

# ---------------------------------------------------------------- 8. -PruneOrphans
section '-PruneOrphans'
home=$work/prune
make_fixture "$home"
printf 'true\n' >"$FAKE_DOCKER_STATE"
out=$(run_script "$home" -ContainerName dsh-container -PruneOrphans)
objects=$home/attachments-home/attachments/v1/objects
assert_missing 'PruneOrphans: сирота удалена' "$objects/${hash_orphan:0:2}/$hash_orphan"
assert_contains 'PruneOrphans: отчёт' 'Вложения  : удалено объектов' "$out"

# ---------------------------------------------------------------- 9. -PruneOrphanAgents
section '-PruneOrphanAgents'
home=$work/orphan
make_fixture "$home"
printf 'true\n' >"$FAKE_DOCKER_STATE"
out=$(run_script "$home" -ContainerName dsh-container -PruneOrphanAgents)
bucket=$home/sessions/--home-node--
assert_contains 'OrphanAgents: добавлено' 'Ничьи агенты: к удалению добавлено 1' "$out"
assert_missing 'OrphanAgents: ORPHAN удалён' "$bucket/session-ORPHAN"
assert_contains 'OrphanAgents: итог 4' 'Готово. Удалено сессий: 4.' "$out"

# несовместимость
home=$work/orphan-conflict
make_fixture "$home"
out=$(run_script "$home" -PruneOrphanAgents -WithSubagents:'$false' 2>&1)
code=$?
assert_eq 'OrphanAgents+noSubagents: код 1' '1' "$code"
assert_contains 'OrphanAgents+noSubagents: сообщение' 'несовместим с -WithSubagents:$false' "$out"

# ---------------------------------------------------------------- 10. -KeepStopped
section '-KeepStopped'
home=$work/keepstopped
make_fixture "$home"
printf 'true\n' >"$FAKE_DOCKER_STATE"
out=$(run_script "$home" -ContainerName dsh-container -KeepStopped)
assert_contains 'KeepStopped: сообщение' 'Контейнер оставлен остановленным' "$out"
assert_eq 'KeepStopped: состояние остановлен' 'false' "$(cat "$FAKE_DOCKER_STATE")"

# ---------------------------------------------------------------- 11. изначально остановленный контейнер
section 'контейнер был остановлен'
home=$work/wasstopped
make_fixture "$home"
printf 'false\n' >"$FAKE_DOCKER_STATE"
out=$(run_script "$home" -ContainerName dsh-container)
assert_contains 'был остановлен: поднят на скан' 'Контейнер поднят на время скана.' "$out"
assert_contains 'был остановлен: оставлен остановленным' 'Контейнер оставлен остановленным (был остановлен до запуска).' "$out"
assert_eq 'был остановлен: состояние' 'false' "$(cat "$FAKE_DOCKER_STATE")"
assert_missing 'был остановлен: A удалена' "$home/sessions/--home-node--/session-A"

# ---------------------------------------------------------------- 12. -KeepBackups
section '-KeepBackups 1'
home=$work/backups
make_fixture "$home"
printf 'true\n' >"$FAKE_DOCKER_STATE"
for stamp in 20200101-000000 20200102-000000 20200103-000000; do
    printf '{}' >"$home/storages/workspace.json.bak-$stamp"
done
out=$(run_script "$home" -ContainerName dsh-container -KeepBackups 1)
count=$(find "$home/storages" -maxdepth 1 -name 'workspace.json.bak-*' | wc -l)
assert_eq 'KeepBackups: осталась одна копия' '1' "$count"
assert_contains 'KeepBackups: отчёт' 'Бэкапы    : удалено старых копий' "$out"

# ---------------------------------------------------------------- 13. node вместо python3
section 'JSON-бэкенд node'
home=$work/nodebackend
make_fixture "$home"
printf 'true\n' >"$FAKE_DOCKER_STATE"
out=$(DSH_CLEAR_JSON_BACKEND=node run_script "$home" -ContainerName dsh-container)
ws=$home/storages/workspace.json
assert_contains 'node: отчёт' 'Готово. Удалено сессий: 3.' "$out"
assert_eq 'node: archived без A и E' 'session-D' "$(python3 -c "import json;print(','.join(json.load(open('$ws'))['global']['archivedSessionIds']))")"
assert_eq 'node: без BOM' '7b' "$(head -c1 "$ws" | od -An -tx1 | tr -d ' \n')"

# ---------------------------------------------------------------- 14. пустая корзина
section 'пустая корзина'
home=$work/empty
make_fixture "$home"
printf '[]' >"$home/trash.json"
out=$(run_script "$home" -ContainerName dsh-container)
assert_contains 'пусто: сообщение' 'Корзина пуста - чистить нечего.' "$out"
assert_contains 'пусто: подсказка' 'Пометить сессию' "$out"

# ---------------------------------------------------------------- 15. нет корзины
section 'нет файла корзины'
home=$work/notrash
make_fixture "$home"
rm -f "$home/trash.json"
out=$(run_script "$home" -ContainerName dsh-container)
assert_contains 'нет корзины: сообщение' 'Корзина не найдена' "$out"

# ---------------------------------------------------------------- 16. невалидный DSH_HOME
section 'невалидный DSH_HOME'
out=$(bash "$script" -DshHome "$work/nonexistent" 2>&1)
code=$?
assert_eq 'нет каталога: код 1' '1' "$code"
assert_contains 'нет каталога: сообщение' 'DSH_HOME не найден' "$out"

# ---------------------------------------------------------------- 17. справка
section 'справка'
out=$(bash "$script" -Help 2>&1)
code=$?
assert_eq 'help: код 0' '0' "$code"
assert_contains 'help: параметры' '-PruneOrphanAgents' "$out"

# ---------------------------------------------------------------- 18. zstd-лог
section 'zstd-лог'
home=$work/zstd
hash_z=$(printf 'd%.0s' {1..64})
rm -rf -- "$home"
mkdir -p "$home/sessions/--home-node--/session-Z" "$home/storages" \
    "$home/attachments-home/attachments/v1/objects/${hash_z:0:2}"
node - "$home/sessions/--home-node--/session-Z/session.jsonl.zstd" "$hash_z" <<'NODE'
const fs = require('node:fs')
const zlib = require('node:zlib')
const [file, hash] = process.argv.slice(2)
const lines = [
  JSON.stringify({ type: 'session/header', version: 4, sessionId: 'session-Z' }),
  JSON.stringify({ type: 'attachment', attachmentId: `sha256:${hash}` }),
]
fs.writeFileSync(file, zlib.zstdCompressSync(Buffer.from(`${lines.join('\n')}\n`, 'utf8')))
NODE
printf 'D' >"$home/attachments-home/attachments/v1/objects/${hash_z:0:2}/$hash_z"
cat >"$home/storages/workspace.json" <<'JSON'
{
  "unit": { "name": "workspace", "version": 2 },
  "global": { "initialized": true, "workspaceIds": [], "archivedSessionIds": ["session-Z"], "pinnedSessionIds": [] },
  "tables": { "workspaces": {} }
}
JSON
printf '[{"sessionId":"session-Z","addedAt":"2026-12-18T00:00:00.000Z"}]' >"$home/trash.json"
printf 'true\n' >"$FAKE_DOCKER_STATE"
out=$(run_script "$home" -ContainerName dsh-container)
assert_contains 'zstd: скан удался' 'Вложения  : просканировано сессий 1, ссылок на вложения 1' "$out"
assert_missing 'zstd: сессия удалена' "$home/sessions/--home-node--/session-Z"
assert_missing 'zstd: вложение удалено' "$home/attachments-home/attachments/v1/objects/${hash_z:0:2}/$hash_z"
assert_contains 'zstd: итог' 'Готово. Удалено сессий: 1.' "$out"

printf '\n---------------------------------------------\n'
printf 'Пройдено: %d, провалено: %d\n' "$pass" "$fail"
if ((fail > 0)); then
    printf 'Провалы:\n' >&2
    printf '  - %s\n' "${failed_names[@]}" >&2
    exit 1
fi
