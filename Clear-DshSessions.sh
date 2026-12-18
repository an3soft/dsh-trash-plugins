#!/usr/bin/env bash
# Clear-DshSessions.sh — порт Clear-DshSessions.ps1 для Linux и WSL.
#
# Набор параметров, значения по умолчанию, порядок шагов и текст сообщений
# повторяют PowerShell-версию: скрипт читает корзину <DSH_HOME>/trash.json,
# сканирует логи сессий внутри контейнера, останавливает контейнер, удаляет
# каталоги сессий, их проекционный кэш и вложения, чистит реестр
# <DSH_HOME>/storages/workspace.json и возвращает контейнер в исходное
# состояние. JSON-правки выполняет python3 или node на хосте (см. json_run).
#
# Файл — UTF-8 без BOM, переводы строк LF.

# $true/$false в сообщениях — литералы синтаксиса PowerShell, а не подстановки bash.
# shellcheck disable=SC2016
set -uo pipefail

# ---------------------------------------------------------------- значения по умолчанию
DshHome=${DSH_HOME:-$HOME/.dsh}
ContainerName='dsh-container'
DockerExe='docker'
StopTimeoutSeconds=30
KeepStopped=0
KeepBackups=2
PruneOrphans=0
PruneOrphanAgents=0
FromTrash=1
FromTrashSet=0
AllArchived=0
WithSubagents=1
WhatIf=0
SessionIds=()

# ---------------------------------------------------------------- служебные функции
info() { printf '%s\n' "$*"; }
warn() { printf 'ПРЕДУПРЕЖДЕНИЕ: %s\n' "$*" >&2; }

# Аналог $PSCmdlet.ShouldProcess: в -WhatIf печатает строку плана и запрещает действие.
should_process() {
    local action=$1 target=$2
    if ((whatIfMode)); then
        printf 'What if: Performing the operation "%s" on target "%s".\n' "$action" "$target"
        return 1
    fi
    return 0
}

die() {
    printf 'ОШИБКА: %s\n' "$*" >&2
    exit 1
}

usage() {
    cat <<'TXT'
Clear-DshSessions.sh — удаляет сессии DeepSeek Harness из корзины (или архивные)
вместе с их вложениями. Порт Clear-DshSessions.ps1 для Linux и WSL.

Откуда берётся список на удаление:
  - корзина <DSH_HOME>/trash.json — сессии, помеченные из чата словом «в корзину»
    (навык trash-session). Это режим по умолчанию: -FromTrash включён, даже если
    файла корзины ещё нет;
  - -AllArchived — весь архив (global.archivedSessionIds), прежнее поведение;
  - -SessionId — явный список, независимо от корзины и архива;
  - -PruneOrphanAgents — вдобавок зависшие субагенты, у которых родитель уже удалён.
Без -AllArchived или -SessionId удаляется ТОЛЬКО корзина — остальной архив не
трогается. Корзину можно явно отключить: -FromTrash:$false (тогда чистится архив).
Успешно удалённые id из корзины убираются.

Что делает:
  1. сканирует логи сессий на ссылки к вложениям и на субагентов (внутри контейнера,
     до его остановки);
  2. останавливает контейнер с dsh (по умолчанию -ContainerName обязателен) и
     убеждается, что он остановлен;
  3. удаляет каталог каждой сессии (sessions/<bucket>/<session-id>) и её
     проекционный кэш storages/session_projcache/sessions/<session-id>.json —
     включая субагентов, а по -PruneOrphanAgents и зависших субагентов;
  4. вычищает id из global.archivedSessionIds, global.pinnedSessionIds и из
     sessionIds всех воркспейсов;
  5. пишет workspace.json без BOM и проверяет результат;
  6. удаляет вложения, на которые не ссылается ни одна оставшаяся сессия;
  7. возвращает контейнер в исходное состояние — в том числе если на шагах 2-6
     была ошибка. Был запущен — запустит снова, был остановлен — оставит
     остановленным (подняв его на время скана логов в пункте 1).

Бэкапы. Перед правкой реестра скрипт делает копию
storages/workspace.json.bak-yyyyMMdd-HHmmss. Копии копились бы с каждым запуском,
поэтому после создания новой скрипт удаляет более старые и оставляет только
последние -KeepBackups штук (по умолчанию две). Метка времени в имени сортируется
как время, так что порядок копий не зависит от mtime.

Субагенты. Субагентская сессия (origin = subagent) — отдельный лог, которого нет
в реестре, поэтому при удалении родителя сама она не удаляется и остаётся
«зависшей». По умолчанию (-WithSubagents = $true) скрипт удаляет их вместе с
родителем — транзитивно, включая субагентов субагентов. Найти их можно только
сканом логов, поэтому без успешного скана (нужен -ContainerName) удаление по
умолчанию ОТМЕНЯЕТСЯ: скрипт выйдет с кодом 1, ничего не изменив. Явный отказ от
субагентов — -WithSubagents:$false: тогда скрипт удалит только сами цели и
сообщит, сколько субагентов останется. Форки не затрагиваются: у них тоже есть
parentSession, но это самостоятельные сессии.

Зависшие субагенты. Если родитель уже удалён (его каталога нет на диске), субагент
никому не принадлежит, но продолжает занимать место и держать вложения. По
умолчанию такие сессии не трогаются: их находит и удаляет только явный ключ
-PruneOrphanAgents (аналог -PruneOrphans для картинок). Ключ тоже требует скана
логов, то есть -ContainerName.

Контейнер нужно останавливать потому, что работающий dsh держит session.lock и
дописывает лог, а главное — держит workspace.json в памяти и перезаписывает файл
целиком при любом изменении реестра, так что правка снаружи была бы потеряна.
Без -ContainerName боевой запуск по умолчанию не выполняется (см. «Субагенты»):
скрипт выйдет с кодом 1 и НЕ изменит workspace.json.

Если хотя бы один каталог удалить не удалось, workspace.json НЕ изменяется.

Вложения. Хранилище адресуется по sha256, то есть одинаковые файлы лежат в одном
экземпляре, а форк сессии копирует транскрипт вместе со ссылками на те же объекты.
Поэтому объект удаляется только тогда, когда на него ссылается хотя бы одна
удаляемая сессия и при этом НИ ОДНА остающаяся. Объекты, на которые не ссылается
никто, не трогаются: их не отличить от только что загруженного вложения, ссылка на
которое ещё не попала в лог. Такие объекты удаляет только явный ключ -PruneOrphans.
Ссылки ищутся в логах: лог — это поток zstd-кадров, и распаковывается он внутри
контейнера, поэтому чистка вложений работает только вместе с -ContainerName и
только когда контейнер запущен. Если скан не удался хотя бы по одному логу,
вложения не трогаются вообще.
Ссылкой считается только строковое значение, целиком равное sha256:<64 hex> — так
harness записывает attachmentId в поле. Хеш, процитированный в тексте сообщения или
в выводе команды, ссылкой не считается.

Провайдер сессий. Всё перечисленное относится к штатному JSONL-провайдеру
(@deepseek-ai/dsh-session-persistence-jsonl): лог — это файлы
sessions/<bucket>/<session-id>/session[.vN].jsonl[.zstd]. Если профиль заменил его
на опциональный SQLite-провайдер (@deepseek-ai/dsh-session-persistence-sqlite),
логи лежат в одном файле <DSH_HOME>/.segments/sessions.sqlite, и скрипт для такого
профиля НЕПРИМЕНИМ: скан логов не найдёт ни субагентов, ни ссылок на вложения, а
удаление каталогов сессий не вычистит базу.

В режиме -WhatIf скрипт ничего не меняет и docker не вызывает вообще: контейнер не
опрашивается и не останавливается, вложения не сканируются — печатается только план
по сессиям, реестру и старым копиям workspace.json.

Параметры:
  -DshHome <path>          Каталог DSH_HOME (по умолчанию $DSH_HOME, затем ~/.dsh).
  -ContainerName <name>    Имя или id контейнера с dsh. По умолчанию dsh-container.
  -DockerExe <path>        Путь к docker, если его нет в PATH. По умолчанию 'docker'.
  -StopTimeoutSeconds <n>  Сколько секунд ждать завершения dsh при остановке (30).
  -KeepStopped             Не запускать контейнер обратно.
  -KeepBackups <1..100>    Сколько копий workspace.json.bak-* оставлять (2).
  -SessionId <id[,id]>     Явный список id вместо корзины и архива.
  -FromTrash <bool>        Чистить корзину. Включено по умолчанию; -FromTrash:$false
                           чистит архив.
  -AllArchived             Чистить весь архив вместо корзины.
  -WithSubagents <bool>    Удалять субагентов вместе с родителем. Включено (true).
  -PruneOrphans            Удалять объекты, на которые не ссылается ни одна сессия.
  -PruneOrphanAgents       Удалять зависших субагентов (синоним -PruneOrphanSubagents).
  -WhatIf                  Напечатать план, ничего не меняя.
  -h, -Help                Эта справка.

Имена параметров и значения нечувствительны к регистру: -dshhome, -KeepStopped,
-WithSubagents:$false, -FromTrash=false — всё работает.

Примеры:
  # посмотреть, что будет удалено из корзины, ничего не меняя
  ./Clear-DshSessions.sh -DshHome /home/node/.dsh -ContainerName dsh-container -WhatIf

  # удалить то, что помечено «в корзину», вместе с субагентами
  ./Clear-DshSessions.sh -DshHome /home/node/.dsh -ContainerName dsh-container

  # то же плюс вычистить из хранилища объекты, на которые никто не ссылается
  ./Clear-DshSessions.sh -DshHome /home/node/.dsh -ContainerName dsh-container -PruneOrphans

  # удалить одну конкретную сессию, ничего не помечая, и не поднимать контейнер
  ./Clear-DshSessions.sh -SessionId session-9963ddc2-8b15-4bd6-b8e1-5dffb6c8de38 -KeepStopped

  # вычистить весь архив, невзирая на корзину (прежнее поведение)
  ./Clear-DshSessions.sh -AllArchived -ContainerName dsh-container
TXT
}

# ---------------------------------------------------------------- разбор аргументов
is_true() {
    # $true/$false в шаблонах — литералы синтаксиса PowerShell.
    # shellcheck disable=SC2016
    case ${1,,} in
        true | 1 | yes | on | '$true') return 0 ;;
        *) return 1 ;;
    esac
}

is_false() {
    # shellcheck disable=SC2016
    case ${1,,} in
        false | 0 | no | off | '$false') return 0 ;;
        *) return 1 ;;
    esac
}

# Значение булева параметра: без значения — true, с $false/false — false.
bool_value() {
    local opt=$1 value=${2-} has=${3:-0}
    if ((has == 0)); then
        printf '1'
        return 0
    fi
    if is_true "$value"; then printf '1'; return 0; fi
    if is_false "$value"; then printf '0'; return 0; fi
    die "параметр $opt ожидает true или false, получено: $value"
}

need_value() {
    local opt=$1
    (( $# >= 2 )) && [[ -n ${2-} ]] && return 0
    die "параметр $opt требует значения"
}

parse_args() {
    local arg name lname value has
    while (( $# > 0 )); do
        arg=$1
        shift
        case $arg in
            --)
                while (( $# > 0 )); do
                    die "неожиданный аргумент: $1"
                done
                ;;
            -h | -H | -help | -Help | --help | -\?)
                usage
                exit 0
                ;;
            '')
                continue
                ;;
            -*)
                ;;
            *)
                die "неожиданный аргумент: $arg (параметры начинаются с '-')"
                ;;
        esac

        name=${arg#-}
        name=${name#-}
        value=''
        has=0
        if [[ $name == *=* ]]; then
            value=${name#*=}
            name=${name%%=*}
            has=1
        elif [[ $name == *:* ]]; then
            value=${name#*:}
            name=${name%%:*}
            has=1
        fi
        lname=$(printf '%s' "$name" | tr '[:upper:]' '[:lower:]')

        case $lname in
            dshhome)
                if ((has)); then DshHome=$value; else need_value "-$name" "${1-}"; DshHome=$1; shift; fi
                ;;
            containername)
                # Пустая строка - осознанный отказ от управления контейнером (как в PS).
                if ((has)); then ContainerName=$value; else ContainerName=${1-}; shift; fi
                ;;
            dockerexe)
                if ((has)); then DockerExe=$value; else need_value "-$name" "${1-}"; DockerExe=$1; shift; fi
                ;;
            stoptimeoutseconds)
                if ((!has)); then need_value "-$name" "${1-}"; value=$1; shift; fi
                [[ $value =~ ^[0-9]+$ ]] || die "параметр -$name ожидает целое число, получено: $value"
                StopTimeoutSeconds=$value
                ;;
            keepstopped)
                KeepStopped=$(bool_value "-$name" "${value-}" "$has")
                ;;
            keepbackups)
                if ((!has)); then need_value "-$name" "${1-}"; value=$1; shift; fi
                [[ $value =~ ^[0-9]+$ ]] || die "параметр -$name ожидает целое число, получено: $value"
                ((value >= 1 && value <= 100)) || die "параметр -$name должен быть в диапазоне 1..100, получено: $value"
                KeepBackups=$value
                ;;
            pruneorphans)
                PruneOrphans=$(bool_value "-$name" "${value-}" "$has")
                ;;
            pruneorphanagents | pruneorphansubagents)
                PruneOrphanAgents=$(bool_value "-$name" "${value-}" "$has")
                ;;
            fromtrash)
                FromTrash=$(bool_value "-$name" "${value-}" "$has")
                FromTrashSet=1
                ;;
            allarchived)
                AllArchived=$(bool_value "-$name" "${value-}" "$has")
                ;;
            withsubagents)
                WithSubagents=$(bool_value "-$name" "${value-}" "$has")
                ;;
            whatif)
                WhatIf=$(bool_value "-$name" "${value-}" "$has")
                ;;
            sessionid)
                local list item
                local -a parts=()
                if ((has)); then
                    list=$value
                else
                    need_value "-$name" "${1-}"
                    list=$1
                    shift
                fi
                IFS=',' read -r -a parts <<<"$list"
                for item in "${parts[@]}"; do
                    item=$(printf '%s' "$item" | tr -d '[:space:]')
                    [[ -n $item ]] && SessionIds+=("$item")
                done
                ;;
            help)
                usage
                exit 0
                ;;
            *)
                die "неизвестный параметр: $arg (справка: -Help)"
                ;;
        esac
    done
}

# ---------------------------------------------------------------- утилиты
join_parts() {
    local base=$1
    shift
    local part
    for part in "$@"; do
        base+=/$part
    done
    printf '%s' "$base"
}

trim() {
    local s=$1
    s=${s#"${s%%[![:space:]]*}"}
    s=${s%"${s##*[![:space:]]}"}
    printf '%s' "$s"
}

# Windows-индексатор/антивирус держат файл секунду; здесь это редкий случай
# смонтированного тома, но попытки сохраняем — поведение то же, что в PS-версии.
remove_path_with_retry() {
    local path=$1 attempt
    for attempt in 1 2 3; do
        if rm -rf -- "$path" 2>/dev/null; then
            return 0
        fi
        (( attempt < 3 )) && sleep 1.5
    done
    rm -rf -- "$path"
}

# Запуск docker с перехватом кода возврата: результат в DOCKER_OUT, код в DOCKER_CODE.
invoke_docker() {
    local out
    out=$("$DockerExe" "$@" 2>&1)
    DOCKER_CODE=$?
    DOCKER_OUT=$(trim "$out")
}

remove_old_workspace_backups() {
    local workspace_path=$1 keep=$2 newest=${3-}
    local dir base newest_name='' file all=() excess=() gone=0

    dir=$(dirname -- "$workspace_path")
    base=$(basename -- "$workspace_path")

    if [[ -n $newest ]]; then
        newest_name=$(basename -- "$newest")
        all+=("$newest")
    fi
    while IFS= read -r file; do
        [[ -z $file ]] && continue
        [[ -n $newest_name && $(basename -- "$file") == "$newest_name" ]] && continue
        all+=("$file")
    done < <(find "$dir" -maxdepth 1 -type f -name "$base.bak-*" -print 2>/dev/null | sort -r)

    if (( ${#all[@]} <= keep )); then
        if (( ${#all[@]} > 0 )); then
            info "$(printf 'Бэкапы    : %d шт., оставляю все (не больше %d).' "${#all[@]}" "$keep")"
        fi
        return 0
    fi

    excess=("${all[@]:keep}")
    for file in "${excess[@]}"; do
        should_process "удалить старый бэкап workspace.json, оставив последние $keep" "$file" || continue
        if remove_path_with_retry "$file"; then
            gone=$((gone + 1))
        else
            warn "не удалось удалить старый бэкап $file"
        fi
    done

    if (( gone > 0 )); then
        info "$(printf 'Бэкапы    : удалено старых копий %d, оставлено %d.' "$gone" "$(( ${#all[@]} - gone ))")"
    fi
}

# ---------------------------------------------------------------- JSON (python3 или node)
json_backend() {
    if [[ -n ${DSH_CLEAR_JSON_BACKEND-} ]]; then
        printf '%s' "$DSH_CLEAR_JSON_BACKEND"
        return 0
    fi
    if command -v python3 >/dev/null 2>&1; then
        printf 'python3'
    elif command -v node >/dev/null 2>&1; then
        printf 'node'
    else
        die 'нужен интерпретатор для правки JSON: установите python3 или node'
    fi
}

# Подкоманды:
#   archived-ids <workspace.json>        — id из global.archivedSessionIds по одному в строке
#   trash-ids <trash.json>               — id из элементов корзины
#   apply <workspace.json> <trash.json|-> <ids-file>
#                                        — вычистить id и проверить результат;
#                                          печатает "<убрано из корзины>\t<осталось>"
json_run() {
    local tool
    tool=$(json_backend)
    if [[ $tool == python3 ]]; then
        python3 - "$@" <<'PY'
import json, os, sys


def fail(message, code=1):
    sys.stderr.write(message + "\n")
    sys.exit(code)


def read_json(path):
    try:
        with open(path, "r", encoding="utf-8") as handle:
            return json.load(handle)
    except Exception as error:  # noqa: BLE001 - сообщение уходит пользователю как есть
        fail("%s: %s" % (path, error), 2)


def write_json(path, value):
    text = json.dumps(value, ensure_ascii=False, indent=2) + "\n"
    tmp = "%s.tmp-%d" % (path, os.getpid())
    with open(tmp, "w", encoding="utf-8", newline="\n") as handle:
        handle.write(text)
    os.replace(tmp, path)


def trash_id(item):
    if isinstance(item, str):
        return item
    if isinstance(item, dict) and isinstance(item.get("sessionId"), str):
        return item["sessionId"]
    return None


command = sys.argv[1]
arguments = sys.argv[2:]

if command in ("archived-ids", "trash-ids"):
    document = read_json(arguments[0])
    if command == "archived-ids":
        global_slot = document.get("global") if isinstance(document, dict) else None
        values = global_slot.get("archivedSessionIds") if isinstance(global_slot, dict) else None
        for value in values or []:
            if isinstance(value, str) and value:
                print(value)
    else:
        items = document if isinstance(document, list) else [document]
        for item in items:
            value = trash_id(item)
            if value:
                print(value)
    sys.exit(0)

if command != "apply":
    fail("неизвестная подкоманда JSON-помощника: %s" % command)

workspace_path, trash_path, ids_path = arguments[0], arguments[1], arguments[2]
targets = set()
with open(ids_path, "r", encoding="utf-8") as handle:
    for line in handle:
        line = line.rstrip("\n")
        if line:
            targets.add(line)


def kept_only(values, where):
    if not isinstance(values, list):
        fail("workspace.json: %s не массив" % where)
    return [value for value in values if not (isinstance(value, str) and value in targets)]


workspace = read_json(workspace_path)
if not isinstance(workspace, dict):
    fail("workspace.json: ожидался объект")

global_slot = workspace.get("global")
if isinstance(global_slot, dict):
    for prop in ("archivedSessionIds", "pinnedSessionIds"):
        if prop in global_slot:
            global_slot[prop] = kept_only(global_slot[prop], "global." + prop)

tables = workspace.get("tables")
if isinstance(tables, dict):
    workspaces = tables.get("workspaces")
    if isinstance(workspaces, dict):
        for workspace_id, record in workspaces.items():
            if isinstance(record, dict) and "sessionIds" in record:
                record["sessionIds"] = kept_only(record["sessionIds"], "sessionIds(%s)" % workspace_id)

write_json(workspace_path, workspace)

with open(workspace_path, "rb") as handle:
    raw = handle.read()
if raw[:3] == b"\xef\xbb\xbf":
    fail("workspace.json записан с BOM")
try:
    check = json.loads(raw.decode("utf-8"))
except Exception as error:  # noqa: BLE001
    fail("workspace.json не разбирается после записи: %s" % error)

left = []
check_global = check.get("global")
if isinstance(check_global, dict):
    for prop in ("archivedSessionIds", "pinnedSessionIds"):
        value = check_global.get(prop)
        if value is not None:
            left += value
check_tables = check.get("tables")
if isinstance(check_tables, dict) and isinstance(check_tables.get("workspaces"), dict):
    for record in check_tables["workspaces"].values():
        if isinstance(record, dict) and record.get("sessionIds") is not None:
            left += record["sessionIds"]
still = [value for value in left if isinstance(value, str) and value in targets]
if still:
    fail("В workspace.json остались ссылки: %s" % ", ".join(still))

problems = []
if isinstance(check_global, dict):
    for prop in ("archivedSessionIds", "pinnedSessionIds"):
        if prop in check_global and not isinstance(check_global[prop], list):
            problems.append("global." + prop)
if isinstance(check_tables, dict) and isinstance(check_tables.get("workspaces"), dict):
    for workspace_id, record in check_tables["workspaces"].items():
        if isinstance(record, dict) and "sessionIds" in record and not isinstance(record["sessionIds"], list):
            problems.append("sessionIds(%s)" % workspace_id)
if problems:
    fail("Список превратился в скаляр: %s" % ", ".join(problems))

dropped = 0
kept = 0
if trash_path != "-" and os.path.isfile(trash_path):
    trash = read_json(trash_path)
    items = trash if isinstance(trash, list) else [trash]
    remaining = []
    for item in items:
        value = trash_id(item)
        if value is not None and value in targets:
            dropped += 1
        else:
            remaining.append(item)
    kept = len(remaining)
    if dropped > 0:
        write_json(trash_path, remaining)

print("%d\t%d" % (dropped, kept))
PY
    else
        node - "$@" <<'JS'
const fs = require('node:fs')
const path = require('node:path')

function fail(message, code = 1) {
  process.stderr.write(message + '\n')
  process.exit(code)
}

function readJson(file) {
  try {
    return JSON.parse(fs.readFileSync(file, 'utf8'))
  } catch (error) {
    fail(`${file}: ${error.message}`, 2)
  }
}

function writeJson(file, value) {
  const tmp = `${file}.tmp-${process.pid}`
  fs.writeFileSync(tmp, `${JSON.stringify(value, null, 2)}\n`, 'utf8')
  fs.renameSync(tmp, file)
}

function trashId(item) {
  if (typeof item === 'string') return item
  if (item !== null && typeof item === 'object' && typeof item.sessionId === 'string') return item.sessionId
  return undefined
}

const [command, ...args] = process.argv.slice(2)

if (command === 'archived-ids' || command === 'trash-ids') {
  const document = readJson(args[0])
  if (command === 'archived-ids') {
    const globalSlot = document !== null && typeof document === 'object' ? document.global : undefined
    const values = globalSlot !== null && typeof globalSlot === 'object' ? globalSlot.archivedSessionIds : undefined
    for (const value of Array.isArray(values) ? values : []) {
      if (typeof value === 'string' && value.length > 0) console.log(value)
    }
  } else {
    const items = Array.isArray(document) ? document : [document]
    for (const item of items) {
      const value = trashId(item)
      if (value !== undefined && value.length > 0) console.log(value)
    }
  }
  process.exit(0)
}

if (command !== 'apply') fail(`неизвестная подкоманда JSON-помощника: ${command}`)

const [workspacePath, trashPath, idsPath] = args
const targets = new Set(
  fs.readFileSync(idsPath, 'utf8').split('\n').filter((line) => line.length > 0),
)

function keptOnly(values, where) {
  if (!Array.isArray(values)) fail(`workspace.json: ${where} не массив`)
  return values.filter((value) => !(typeof value === 'string' && targets.has(value)))
}

const workspace = readJson(workspacePath)
if (workspace === null || typeof workspace !== 'object' || Array.isArray(workspace)) {
  fail('workspace.json: ожидался объект')
}

const globalSlot = workspace.global
if (globalSlot !== null && typeof globalSlot === 'object') {
  for (const prop of ['archivedSessionIds', 'pinnedSessionIds']) {
    if (Object.hasOwn(globalSlot, prop)) globalSlot[prop] = keptOnly(globalSlot[prop], `global.${prop}`)
  }
}

if (workspace.tables !== null && typeof workspace.tables === 'object') {
  const workspaces = workspace.tables.workspaces
  if (workspaces !== null && typeof workspaces === 'object') {
    for (const [workspaceId, record] of Object.entries(workspaces)) {
      if (record !== null && typeof record === 'object' && Object.hasOwn(record, 'sessionIds')) {
        record.sessionIds = keptOnly(record.sessionIds, `sessionIds(${workspaceId})`)
      }
    }
  }
}

writeJson(workspacePath, workspace)

const raw = fs.readFileSync(workspacePath)
if (raw.length >= 3 && raw[0] === 0xef && raw[1] === 0xbb && raw[2] === 0xbf) {
  fail('workspace.json записан с BOM')
}
let check
try {
  check = JSON.parse(raw.toString('utf8'))
} catch (error) {
  fail(`workspace.json не разбирается после записи: ${error.message}`)
}

const left = []
if (check.global !== null && typeof check.global === 'object') {
  for (const prop of ['archivedSessionIds', 'pinnedSessionIds']) {
    if (check.global[prop] !== undefined && check.global[prop] !== null) left.push(...check.global[prop])
  }
}
if (check.tables !== null && typeof check.tables === 'object'
  && check.tables.workspaces !== null && typeof check.tables.workspaces === 'object') {
  for (const record of Object.values(check.tables.workspaces)) {
    if (record !== null && typeof record === 'object' && Array.isArray(record.sessionIds)) left.push(...record.sessionIds)
  }
}
const still = left.filter((value) => typeof value === 'string' && targets.has(value))
if (still.length > 0) fail(`В workspace.json остались ссылки: ${still.join(', ')}`)

const problems = []
if (check.global !== null && typeof check.global === 'object') {
  for (const prop of ['archivedSessionIds', 'pinnedSessionIds']) {
    if (Object.hasOwn(check.global, prop) && !Array.isArray(check.global[prop])) problems.push(`global.${prop}`)
  }
}
if (check.tables !== null && typeof check.tables === 'object'
  && check.tables.workspaces !== null && typeof check.tables.workspaces === 'object') {
  for (const [workspaceId, record] of Object.entries(check.tables.workspaces)) {
    if (record !== null && typeof record === 'object' && Object.hasOwn(record, 'sessionIds')
      && !Array.isArray(record.sessionIds)) problems.push(`sessionIds(${workspaceId})`)
  }
}
if (problems.length > 0) fail(`Список превратился в скаляр: ${problems.join(', ')}`)

let dropped = 0
let kept = 0
if (trashPath !== '-' && fs.existsSync(trashPath) && fs.statSync(trashPath).isFile()) {
  const trash = readJson(trashPath)
  const items = Array.isArray(trash) ? trash : [trash]
  const remaining = []
  for (const item of items) {
    const value = trashId(item)
    if (value !== undefined && targets.has(value)) dropped += 1
    else remaining.push(item)
  }
  kept = remaining.length
  if (dropped > 0) writeJson(trashPath, remaining)
}

console.log(`${dropped}\t${kept}`)
JS
    fi
}

# ---------------------------------------------------------------- скан логов (node внутри контейнера)
read -r -d '' NodeScan <<'NODESCAN'
const fs = require('fs'), zlib = require('zlib'), path = require('path');
const root = process.env.DSH_HOME || '/home/node/.dsh';
const EXACT = /^sha256:[0-9a-f]{64}$/;
const ANY = /(?<![0-9a-f])[0-9a-f]{64}(?![0-9a-f])/g;
const LOG = /^session(?:\.v([1-9][0-9]*))?\.jsonl(\.zstd)?$/;

// Один каталог сессии может содержать несколько поколений лога (session.jsonl,
// session.v3.jsonl.zstd, ...). Читаем все: ссылки объединяем, заголовок берём из
// любого разобравшегося файла, а сессию печатаем один раз.
function sessions(dir, acc) {
  let list;
  try { list = fs.readdirSync(dir, { withFileTypes: true }); } catch (e) { return acc; }
  const logs = [];
  for (const e of list) {
    const p = path.join(dir, e.name);
    if (e.isDirectory()) { sessions(p, acc); continue; }
    if (LOG.test(e.name)) logs.push({ path: p, zstd: e.name.endsWith('.zstd') });
  }
  if (logs.length > 0) acc.push({ id: path.basename(dir), logs });
  return acc;
}

function readLog(file) {
  const bytes = fs.readFileSync(file.path);
  return (file.zstd ? zlib.zstdDecompressSync(bytes) : bytes).toString('utf8');
}

// Ссылкой считается строковое ЗНАЧЕНИЕ, целиком равное "sha256:<64 hex>": именно так
// harness пишет attachmentId (attachment-local сверяет id с /^sha256:[a-f0-9]{64}$/).
// Хеш, процитированный внутри текста сообщения или вывода команды, - это одна длинная
// строка, а не значение поля, поэтому ссылкой он не считается и файл не защищает.
function collect(value, out) {
  if (typeof value === 'string') {
    if (EXACT.test(value)) out.add(value.slice(7));
    return;
  }
  if (Array.isArray(value)) {
    for (const item of value) collect(item, out);
    return;
  }
  if (value && typeof value === 'object') {
    for (const key of Object.keys(value)) collect(value[key], out);
  }
}

let scanned = 0;
for (const session of sessions(path.join(root, 'sessions'), [])) {
  const sid = session.id;
  const texts = [];
  let broken = null;
  for (const file of session.logs) {
    try { texts.push(readLog(file)); }
    catch (e) { broken = e.message; }
  }
  if (broken !== null) {
    console.log('ERROR\t' + sid + '\t' + broken);
    process.exitCode = 1;
    continue;
  }
  scanned++;
  console.log('SESSION\t' + sid);
  // Субагентская сессия (origin === "subagent") ссылается на родителя. Форки тоже
  // несут parentSession, но origin у них нет - их удалять вместе с родителем нельзя.
  let header = null;
  for (const text of texts) {
    try { header = JSON.parse(text.split('\n', 1)[0]); break; } catch (e) {}
  }
  if (header !== null && header.origin === 'subagent' && typeof header.parentSession === 'string') {
    console.log('SUB\t' + sid + '\t' + header.parentSession);
  }
  const found = new Set();
  let loose = 0;
  for (const text of texts) {
    for (const line of text.split('\n')) {
      if (line.trim() === '') continue;
      try {
        collect(JSON.parse(line), found);
      } catch (e) {
        // строка не разобралась как JSON - считаем ссылкой любой 64-hex в ней (в пользу сохранения)
        loose++;
        for (const hash of line.match(ANY) || []) found.add(hash);
      }
    }
  }
  for (const hash of found) console.log('REF\t' + sid + '\t' + hash);
  if (loose > 0) console.log('LOOSE\t' + sid + '\t' + loose);
}
console.log('SCANNED\t' + scanned);
NODESCAN

# ---------------------------------------------------------------- начало работы
parse_args "$@"

[[ -d $DshHome ]] || die "DSH_HOME не найден: $DshHome"
dshRoot=$(cd -- "$DshHome" && pwd -P) || die "DSH_HOME не найден: $DshHome"

workspaceJson=$(join_parts "$dshRoot" storages workspace.json)
sessionsRoot=$(join_parts "$dshRoot" sessions)
projRoot=$(join_parts "$dshRoot" storages session_projcache sessions)

# Хранилище вложений: по умолчанию <DSH_HOME>/attachments, но конфигом
# attachment-local оно может быть уведено в сторону (например, attachments-home).
objectsRoot=''
for candidate in \
    "$(join_parts "$dshRoot" attachments-home attachments v1 objects)" \
    "$(join_parts "$dshRoot" attachments v1 objects)"; do
    if [[ -z $objectsRoot && -d $candidate ]]; then
        objectsRoot=$candidate
    fi
done

for required in "$workspaceJson" "$sessionsRoot"; do
    [[ -e $required ]] || die "Не похоже на DSH_HOME: нет $required"
done

info "$(printf 'DSH_HOME  : %s' "$dshRoot")"

if ((PruneOrphanAgents)) && ((!WithSubagents)); then
    die '-PruneOrphanAgents несовместим с -WithSubagents:$false: удаление ничьих субагентов - это и есть удаление субагентов.'
fi

# ---------------------------------------------------------------- контейнер
# В -WhatIf реального удаления не будет, поэтому контейнер не трогаем и даже не опрашиваем.
whatIfMode=$WhatIf
containerWasRunning=0
manageContainer=0
weStartedContainer=0
containerUp=0

if ((whatIfMode)); then
    if [[ -n $ContainerName ]]; then
        info "$(printf 'Контейнер : %s - в -WhatIf не опрашивается; в боевом запуске будет остановлен и запущен.' "$ContainerName")"
    else
        info 'Контейнер : в -WhatIf не опрашивается.'
    fi
elif [[ -n $ContainerName ]]; then
    manageContainer=1
    command -v "$DockerExe" >/dev/null 2>&1 \
        || die "не найден '$DockerExe'. Если docker не в PATH, укажите полный путь: -DockerExe /usr/bin/docker"
    invoke_docker inspect -f '{{.State.Running}}' "$ContainerName"
    if ((DOCKER_CODE != 0)); then
        die "контейнер '$ContainerName' не найден: $DOCKER_OUT. Список: $DockerExe ps -a"
    fi
    [[ $DOCKER_OUT == 'true' ]] && containerWasRunning=1
    containerUp=$containerWasRunning
    stateText='остановлен'
    ((containerWasRunning)) && stateText='запущен'
    info "$(printf 'Контейнер : %s - %s' "$ContainerName" "$stateText")"
else
    info 'Контейнер : не указан (-ContainerName) - считаю, что dsh уже остановлен вручную.'
    if command -v "$DockerExe" >/dev/null 2>&1; then
        invoke_docker ps --format '{{.ID}}  {{.Names}}  {{.Image}}'
        if ((DOCKER_CODE == 0)) && [[ -n $DOCKER_OUT ]]; then
            info 'Запущенные контейнеры (нужный передайте в -ContainerName):'
            while IFS= read -r line; do
                info "   $(trim "$line")"
            done <<<"$DOCKER_OUT"
        fi
    fi
fi

# ---------------------------------------------------------------- цели
trashJson=$(join_parts "$dshRoot" trash.json)
trashExists=0
[[ -f $trashJson ]] && trashExists=1

trashIds=()
if ((trashExists)); then
    trashOut=''
    if ! trashOut=$(json_run trash-ids "$trashJson"); then
        die "корзина $trashJson не читается как JSON"
    fi
    while IFS= read -r line; do
        [[ -n $line ]] && trashIds+=("$line")
    done <<<"$trashOut"
fi

if ((FromTrashSet)) && ((FromTrash)) && ((AllArchived)); then
    die 'Укажите что-то одно: -FromTrash или -AllArchived (по умолчанию -FromTrash включён).'
fi

# По умолчанию чистим корзину: -FromTrash включён. Архив - только по -AllArchived
# или при явном -FromTrash:$false.
useTrash=0
if (( ${#SessionIds[@]} > 0 )); then
    useTrash=0
elif ((AllArchived)); then
    useTrash=0
elif ((FromTrash)); then
    useTrash=1
else
    useTrash=0
fi

targets=()
if (( ${#SessionIds[@]} > 0 )); then
    targets=("${SessionIds[@]}")
    info 'Источник  : -SessionId (явный список)'
elif ((useTrash)); then
    targets=("${trashIds[@]}")
    if ((trashExists)); then
        info "$(printf 'Источник  : корзина %s' "$trashJson")"
    else
        info "$(printf 'Источник  : корзина %s (файла нет)' "$trashJson")"
    fi
else
    archivedOut=''
    if ! archivedOut=$(json_run archived-ids "$workspaceJson"); then
        die "workspace.json не читается как JSON: $workspaceJson"
    fi
    while IFS= read -r line; do
        [[ -n $line ]] && targets+=("$line")
    done <<<"$archivedOut"
    if ((AllArchived)); then
        if ((trashExists)); then
            info 'Источник  : весь архив (-AllArchived) - корзина проигнорирована'
        else
            info 'Источник  : весь архив (-AllArchived)'
        fi
    else
        info 'Источник  : весь архив (-FromTrash:$false)'
    fi
fi

# уникальные непустые id с сохранением порядка
if (( ${#targets[@]} > 0 )); then
    mapfile -t targets < <(printf '%s\n' "${targets[@]}" | awk 'NF && !seen[$0]++')
else
    targets=()
fi

if (( ${#targets[@]} == 0 )) && ((!PruneOrphans)) && ((!PruneOrphanAgents)); then
    if ((useTrash)); then
        if ((trashExists)); then
            info 'Корзина пуста - чистить нечего.'
        else
            info "$(printf 'Корзина не найдена: %s - чистить нечего.' "$trashJson")"
        fi
        info 'Пометить сессию: напишите «в корзину» в её чате. Удалить весь архив: -AllArchived'
    else
        info 'Архивных сессий нет - чистить нечего.'
        info 'Вычистить из хранилища объекты, на которые никто не ссылается: -PruneOrphans'
    fi
    info 'Удалить зависших субагентов (родитель уже удалён): -PruneOrphanAgents -ContainerName <имя>'
    exit 0
fi

if (( ${#targets[@]} > 0 )); then
    info "$(printf 'Целей     : %d' "${#targets[@]}")"
    for sid in "${targets[@]}"; do
        info "   - $sid"
    done
fi

# каталог сессии называется ровно как её id и лежит в бакете по рабочему каталогу.
# Берём только каталоги с логом сессии (или с session.lock на POSIX): сам бакет
# вложенным каталогом тоже попадает в рекурсию, но сессией не является.
sessionLogPattern='^session(\.v[1-9][0-9]*)?\.jsonl(\.zstd)?$'
declare -A sessionDirs=()
while IFS= read -r -d '' dir; do
    name=$(basename -- "$dir")
    [[ -n ${sessionDirs[$name]-} ]] && continue
    isSessionDir=0
    [[ -e $dir/session.lock ]] && isSessionDir=1
    if ((!isSessionDir)); then
        while IFS= read -r -d '' file; do
            if [[ ${file##*/} =~ $sessionLogPattern ]]; then
                isSessionDir=1
                break
            fi
        done < <(find "$dir" -maxdepth 1 -type f -print0 2>/dev/null)
    fi
    ((isSessionDir)) && sessionDirs[$name]=$dir
done < <(find "$sessionsRoot" -mindepth 1 -type d -print0 2>/dev/null)

declare -A targetSet=()
for sid in "${targets[@]}"; do
    targetSet[$sid]=1
done

# ---------------------------------------------------------------- ссылки на вложения
# Хеш -> сессии, в логах которых он встречается. Скан идёт до остановки контейнера.
declare -A attachmentRefs=()   # hash -> sid'ы через перевод строки
scanOk=0
scanNote=''

# Логи сессий распаковываются внутри контейнера, поэтому остановленный контейнер
# приходится поднять на время скана. В конце скрипт вернёт его в исходное состояние:
# если он был остановлен - останется остановленным.
if ((manageContainer)) && ((!containerWasRunning)) && ((!whatIfMode)); then
    invoke_docker start "$ContainerName"
    if ((DOCKER_CODE != 0)); then
        # Не поднялся - не беда только для вложений. Субагентов без скана не найти,
        # поэтому боевой запуск по умолчанию будет отменён (см. проверку ниже).
        warn "не удалось поднять контейнер для скана логов: $DOCKER_OUT"
    else
        weStartedContainer=1
        for _ in $(seq 1 40); do
            invoke_docker inspect -f '{{.State.Running}}' "$ContainerName"
            if ((DOCKER_CODE == 0)) && [[ $DOCKER_OUT == 'true' ]]; then
                containerUp=1
                break
            fi
            sleep 0.5
        done
        if ((containerUp)); then
            info 'Контейнер поднят на время скана.'
        else
            info 'Контейнер не удалось поднять для скана логов.'
        fi
    fi
fi

declare -A subagentParents=()
loose=0
if ((whatIfMode)); then
    info 'Вложения  : в -WhatIf не сканируются; в боевом запуске удаляются только те, что не нужны оставшимся сессиям.'
    if ((WithSubagents)); then
        if [[ -n $ContainerName ]]; then
            info 'Субагенты : в -WhatIf состав субагентов неизвестен (нужен скан логов) - в боевом запуске они будут добавлены к удаляемым.'
        else
            info 'Субагенты : без -ContainerName боевой запуск будет отменён - состав субагентов неизвестен, а удалять без них запрещено.'
        fi
    fi
    if ((PruneOrphanAgents)); then
        info 'Ничьи агенты: в -WhatIf не ищутся (нужен скан логов) - в боевом запуске они будут добавлены к удаляемым.'
    fi
elif ((!manageContainer)); then
    scanNote='логи не просканированы: не указан -ContainerName'
elif ((!containerUp)); then
    scanNote='логи не просканированы: контейнер не запущен, а распаковка логов выполняется внутри него'
else
    scanOut=$("$DockerExe" exec -i "$ContainerName" node - <<<"$NodeScan" 2>&1)
    scanCode=$?
    # docker.exe из WSL может отдать CRLF: табы и поля иначе склеятся.
    scanOut=${scanOut//$'\r'/}

    sessions=()
    errors=()
    while IFS=$'\t' read -r part0 part1 part2; do
        case $part0 in
            SESSION) [[ -n ${part1-} ]] && sessions+=("$part1") ;;
            REF)
                [[ -z ${part1-} || -z ${part2-} ]] && continue
                if [[ -n ${attachmentRefs[$part2]-} ]]; then
                    attachmentRefs[$part2]+=$'\n'$part1
                else
                    attachmentRefs[$part2]=$part1
                fi
                ;;
            ERROR) errors+=("${part1-}: ${part2-}") ;;
            LOOSE) loose=$((loose + ${part2:-0})) ;;
            SUB) [[ -n ${part1-} && -n ${part2-} ]] && subagentParents[$part1]=$part2 ;;
        esac
    done <<<"$scanOut"

    unknown=()
    for sid in "${sessions[@]-}"; do
        [[ -z $sid ]] && continue
        [[ -n ${sessionDirs[$sid]-} ]] || unknown+=("$sid")
    done
    # Каталог без разобранного лога - это либо повреждённый лог, либо старое
    # поколение, которого нет в контейнере. Такую сессию нельзя считать
    # просканированной: её субагенты и вложения остались бы неизвестны.
    declare -A scannedSet=()
    for sid in "${sessions[@]-}"; do
        scannedSet[$sid]=1
    done
    missingLogs=()
    while IFS= read -r sid; do
        [[ -n $sid ]] && missingLogs+=("$sid")
    done < <(printf '%s\n' "${!sessionDirs[@]}" | while IFS= read -r name; do
        [[ -n ${scannedSet[$name]-} ]] || printf '%s\n' "$name"
    done | sort)

    if ((scanCode != 0)) || (( ${#errors[@]} > 0 )); then
        detail=$(IFS=';'; printf '%s' "${errors[*]-}")
        if [[ -z $detail ]]; then
            detail=$(printf 'код возврата %d: %s' "$scanCode" "$(trim "$scanOut")")
        fi
        scanNote=$(printf 'скан логов не удался (%s)' "$detail")
    elif (( ${#sessions[@]} == 0 )); then
        scanNote='логов сессий внутри контейнера не найдено'
    elif (( ${#unknown[@]} > 0 )); then
        scanNote=$(printf 'контейнер читает другой DSH_HOME: эти сессии не найдены на диске (%s)' \
            "$(IFS=', '; printf '%s' "${unknown[*]}")")
    elif (( ${#missingLogs[@]} > 0 )); then
        scanNote=$(printf 'не удалось прочитать логи сессий: %s' \
            "$(IFS=', '; printf '%s' "${missingLogs[*]}")")
    else
        scanOk=1
        info "$(printf 'Вложения  : просканировано сессий %d, ссылок на вложения %d' "${#sessions[@]}" "${#attachmentRefs[@]}")"
        if ((loose > 0)); then
            info "$(printf '            в %d строках лог не разобрался как JSON - там искали по тексту' "$loose")"
        fi
        if [[ -z $objectsRoot ]]; then
            scanNote='хранилище вложений не найдено - чистить нечего'
        fi
    fi
fi

# ---------------------------------------------------------------- субагенты
# Субагент - отдельная сессия со своим логом. Когда удаляют родителя, сам он не
# удаляется: в реестре его нет, зацепить нечем. Считаем его частью дерева только
# по явному признаку origin === "subagent" (у форков тоже есть parentSession, но
# они самостоятельные сессии, и трогать их нельзя) и только транзитивно.
declare -A covered=()
orphanAgents=()
if ((scanOk)); then
    # Кого накрывает удаление целей: сами цели и все их субагенты (транзитивно).
    for sid in "${targets[@]}"; do
        covered[$sid]=1
    done
    grew=1
    while ((grew)); do
        grew=0
        for child in "${!subagentParents[@]}"; do
            if [[ -z ${covered[$child]-} && -n ${covered[${subagentParents[$child]}]-} ]]; then
                covered[$child]=1
                grew=1
            fi
        done
    done

    # Ничьи субагенты: родителя уже нет на диске (его каталог удалён), и удаление
    # целей их не накрывает.
    orphanSeeds=()
    while IFS= read -r child; do
        [[ -n $child ]] && orphanSeeds+=("$child")
    done < <(printf '%s\n' "${!subagentParents[@]}" | while IFS= read -r child; do
        parent=${subagentParents[$child]}
        if [[ -z ${sessionDirs[$parent]-} && -z ${covered[$child]-} ]]; then
            printf '%s\n' "$child"
        fi
    done | sort)

    if (( ${#orphanSeeds[@]} > 0 )); then
        # Потомки ничьих субагентов тоже ничьи: считаем всё дерево.
        declare -A orphanTree=()
        for sid in "${!covered[@]}"; do
            orphanTree[$sid]=1
        done
        for sid in "${orphanSeeds[@]}"; do
            orphanTree[$sid]=1
        done
        grew=1
        while ((grew)); do
            grew=0
            for child in "${!subagentParents[@]}"; do
                if [[ -z ${orphanTree[$child]-} && -n ${orphanTree[${subagentParents[$child]}]-} ]]; then
                    orphanTree[$child]=1
                    grew=1
                fi
            done
        done
        while IFS= read -r sid; do
            [[ -n $sid && -z ${covered[$sid]-} ]] && orphanAgents+=("$sid")
        done < <(printf '%s\n' "${!orphanTree[@]}" | sort)
    fi

    if ((PruneOrphanAgents)) && (( ${#orphanAgents[@]} > 0 )); then
        targets+=("${orphanAgents[@]}")
        # Цели уже содержат ничьих агентов: иначе они попадут в extra и будут удалены дважды.
        for sid in "${orphanAgents[@]}"; do
            targetSet[$sid]=1
        done
        covered=()
        for sid in "${!orphanTree[@]}"; do
            covered[$sid]=1
        done
        info "$(printf 'Ничьи агенты: к удалению добавлено %d шт. (субагенты без родителя и их потомки)' "${#orphanAgents[@]}")"
        for sid in "${orphanAgents[@]}"; do
            info "$(printf '   + %s  (родитель %s)' "$sid" "${subagentParents[$sid]}")"
        done
    elif (( ${#orphanAgents[@]} > 0 )); then
        info "$(printf 'Ничьи агенты: без родителя %d шт. - удалить их: -PruneOrphanAgents' "${#orphanAgents[@]}")"
    elif ((PruneOrphanAgents)); then
        info 'Ничьи агенты: субагентов без родителя не найдено.'
    fi

    extra=()
    for sid in "${!covered[@]}"; do
        [[ -n ${targetSet[$sid]-} ]] || extra+=("$sid")
    done
    if (( ${#extra[@]} > 0 )); then
        if ((WithSubagents)); then
            targets+=("${extra[@]}")
            info "$(printf 'Субагенты : к удалению добавлено %d' "${#extra[@]}")"
            for sid in "${extra[@]}"; do
                info "   + $sid"
            done
            for sid in "${extra[@]}"; do
                targetSet[$sid]=1
            done
        else
            info "$(printf 'Субагенты : у удаляемых сессий есть субагенты (%d шт.) - они останутся и будут держать свои вложения' "${#extra[@]}")"
            info '            удалить их вместе с родителем: -WithSubagents:$true'
        fi
    fi
elif ((WithSubagents)) && ((!whatIfMode)); then
    warn 'субагенты не будут удалены: состав субагентов неизвестен без скана логов'
fi

# цель могла быть добавлена выше — набор для проверок обновляем
for sid in "${targets[@]}"; do
    targetSet[$sid]=1
done

stoppedByUs=0
cleanupDone=0

# Возвращаем контейнер в исходное состояние даже если выше была ошибка.
# В -WhatIf сюда не заходим вовсе: контейнер не трогали.
cleanup_container() {
    ((cleanupDone)) && return 0
    cleanupDone=1
    ((manageContainer)) || return 0

    # Контейнер поднимали только ради скана, а дальше работа прервалась (например,
    # отказ от удаления без субагентов): вернуть его в остановленное состояние.
    if ((weStartedContainer)) && ((!stoppedByUs)); then
        invoke_docker stop -t "$StopTimeoutSeconds" "$ContainerName"
        if ((DOCKER_CODE == 0)); then
            stoppedByUs=1
            containerUp=0
        else
            warn "не удалось остановить контейнер: $DOCKER_OUT. Остановите вручную: $DockerExe stop $ContainerName"
        fi
    fi

    if ((KeepStopped)); then
        if ((stoppedByUs)); then
            info 'Контейнер оставлен остановленным (-KeepStopped).'
        else
            warn "контейнер остался запущенным: остановите его вручную: $DockerExe stop $ContainerName"
        fi
    elif ((containerWasRunning)); then
        if ((!stoppedByUs)); then
            # Работа прервалась до остановки (например, отказ от удаления без
            # субагентов) - контейнер и не трогали.
            info 'Контейнер оставлен запущенным.'
        else
            invoke_docker start "$ContainerName"
            if ((DOCKER_CODE != 0)); then
                warn "не удалось запустить контейнер: $DOCKER_OUT. Запустите вручную: $DockerExe start $ContainerName"
            else
                info 'Контейнер запущен.'
            fi
        fi
    elif ((weStartedContainer)); then
        # Он был остановлен до запуска, мы поднимали его только ради скана - оставляем как было.
        if ((stoppedByUs)); then
            info 'Контейнер оставлен остановленным (был остановлен до запуска).'
        else
            warn "контейнер остался запущенным: остановите его вручную: $DockerExe stop $ContainerName"
        fi
    fi
    return 0
}
trap cleanup_container EXIT

# ------------------------------------------------------------ запрет удаления без субагентов
# Раньше скрипт молча удалял только саму сессию, если не мог просканировать логи.
# Из-за этого после каждого такого запуска оставались зависшие субагенты, которых
# уже нечем зацепить. Теперь по умолчанию удаление без успешного скана запрещено:
# отказ от субагентов должен быть явным (-WithSubagents:$false).
needsAgentScan=0
((WithSubagents)) && { (( ${#targets[@]} > 0 )) || ((PruneOrphanAgents)); } && needsAgentScan=1
if ((!whatIfMode)) && ((needsAgentScan)) && ((!scanOk)); then
    why=$scanNote
    [[ -z $why ]] && why='логи сессий не просканированы'
    message=$(printf 'Удаление отменено: состав субагентов неизвестен - %s. ' "$why")
    message+='По умолчанию сессия удаляется вместе с субагентами и их вложениями, поэтому без скана логов '
    message+='удалять нельзя: иначе останутся зависшие субагенты. '
    message+='Передайте -ContainerName (контейнер должен быть доступен), чтобы скрипт просканировал логи.'
    if ((!PruneOrphanAgents)); then
        message+=' Если субагенты должны остаться - явный отказ: -WithSubagents:$false.'
    fi
    die "$message"
fi

# ------------------------------------------------------------ бэкап
# Копия нужна только если будет переписан реестр. Субагенты и ничьи агенты уже
# добавлены к целям, поэтому здесь видно окончательное число удаляемых сессий.
stamp=$(date +%Y%m%d-%H%M%S)
backup="$workspaceJson.bak-$stamp"
if (( ${#targets[@]} > 0 )); then
    if should_process "создать резервную копию $backup" "$workspaceJson"; then
        cp -f -- "$workspaceJson" "$backup" || die "не удалось создать резервную копию $backup"
        info "$(printf 'Бэкап     : %s' "$backup")"
    fi
fi
# Копии не должны копиться: держим только последние -KeepBackups. Новая копия уже
# создана; в -WhatIf её ещё нет, но в плане она тоже самая свежая - иначе план
# разъедется с боевым запуском на одну копию.
if (( ${#targets[@]} > 0 )); then
    remove_old_workspace_backups "$workspaceJson" "$KeepBackups" "$backup"
fi

# ------------------------------------------------------------ остановка контейнера
# Останавливаем и тот случай, когда мы сами подняли его ради скана.
if ((manageContainer)) && { ((containerWasRunning)) || ((weStartedContainer)); }; then
    invoke_docker stop -t "$StopTimeoutSeconds" "$ContainerName"
    ((DOCKER_CODE == 0)) || die "docker stop вернул код $DOCKER_CODE: $DOCKER_OUT"
    stoppedByUs=1

    invoke_docker inspect -f '{{.State.Running}}' "$ContainerName"
    if ((DOCKER_CODE != 0)) || [[ $DOCKER_OUT != 'false' ]]; then
        die "контейнер '$ContainerName' всё ещё запущен после docker stop - удаление отменено"
    fi
    info 'Контейнер остановлен.'
fi

# ------------------------------------------------------------ удаление файлов
failed=()
removed=0

for sid in "${targets[@]}"; do
    if [[ -n ${sessionDirs[$sid]-} ]]; then
        dir=${sessionDirs[$sid]}
        if should_process 'удалить каталог сессии' "$dir"; then
            if remove_path_with_retry "$dir"; then
                removed=$((removed + 1))
                info "$(printf 'удалено   : %s' "$dir")"
            else
                failed+=("$sid")
                warn "не удалось удалить $dir"
            fi
        fi
    else
        warn "каталог сессии не найден (уже удалён?): $sid"
    fi

    proj=$(join_parts "$projRoot" "$sid.json")
    if [[ -e $proj ]]; then
        if should_process 'удалить проекционный кэш' "$proj"; then
            if remove_path_with_retry "$proj"; then
                info "$(printf 'удалено   : %s' "$proj")"
            else
                failed+=("$sid")
                warn "не удалось удалить $proj"
            fi
        fi
    fi
done

if (( ${#failed[@]} > 0 )); then
    die "$(printf 'Не удалось удалить: %s. workspace.json НЕ изменён. Если контейнер запущен - передайте -ContainerName.' \
        "$(IFS=', '; printf '%s' "${failed[*]}")")"
fi

# ------------------------------------------------------------ чистка ссылок
# При пустом наборе целей (-PruneOrphans без архива) реестр не трогаем вовсе.
droppedTrash=0
keptTrash=0
if (( ${#targets[@]} > 0 )); then
    if ((whatIfMode)); then
        # -WhatIf: ни реестр, ни корзина не меняются - печатаем только план.
        should_process 'записать очищенный реестр' "$workspaceJson" || true
        if ((trashExists)); then
            should_process 'убрать удалённые сессии из корзины' "$trashJson" || true
        fi
    else
        idsFile=$(mktemp "${TMPDIR:-/tmp}/dsh-clear-ids.XXXXXX")
        printf '%s\n' "${targets[@]}" >"$idsFile"
        trashArgument='-'
        ((trashExists)) && trashArgument=$trashJson
        if ! applyOut=$(json_run apply "$workspaceJson" "$trashArgument" "$idsFile"); then
            rm -f -- "$idsFile"
            die "не удалось очистить workspace.json - восстановите из $backup"
        fi
        rm -f -- "$idsFile"
        IFS=$'\t' read -r droppedTrash keptTrash <<<"$applyOut"
        info 'workspace.json очищен и проверен.'

        # Удалённые id из корзины убираем, чтобы она не копила мёртвые записи.
        if ((trashExists)) && ((droppedTrash > 0)); then
            info "$(printf 'Корзина   : убрано записей %d, осталось %d' "$droppedTrash" "$keptTrash")"
        fi
    fi
fi

# ------------------------------------------------------------ вложения
if ((scanOk)) && [[ -n $objectsRoot ]]; then
    declare -A byName=()
    while IFS= read -r -d '' file; do
        name=${file##*/}
        [[ -n ${byName[$name]-} ]] || byName[$name]=$file
    done < <(find "$objectsRoot" -type f -print0 2>/dev/null)

    doomed=()
    for hash in "${!attachmentRefs[@]}"; do
        onlyTargets=1
        while IFS= read -r user; do
            [[ -z $user ]] && continue
            if [[ -z ${targetSet[$user]-} ]]; then
                onlyTargets=0
                break
            fi
        done <<<"${attachmentRefs[$hash]}"
        ((onlyTargets)) && doomed+=("$hash")
    done

    # Сироты: файлы, на которые не ссылается ни одна сессия. По умолчанию не трогаем -
    # так выглядит и только что вставленная в поле ввода картинка: она уже загружена в
    # хранилище, но ссылка появится лишь после отправки сообщения.
    orphans=()
    for name in "${!byName[@]}"; do
        [[ -n ${attachmentRefs[$name]-} ]] || orphans+=("$name")
    done
    if ((PruneOrphans)); then
        for hash in "${orphans[@]-}"; do
            [[ -n $hash ]] && doomed+=("$hash")
        done
    fi

    orphan_size_kb() {
        local total=0 hash size
        for hash in "${orphans[@]-}"; do
            [[ -z $hash || -z ${byName[$hash]-} ]] && continue
            size=$(stat -c %s -- "${byName[$hash]}" 2>/dev/null) || size=0
            total=$((total + size))
        done
        awk -v bytes="$total" 'BEGIN { printf "%.1f", bytes / 1024 }'
    }

    if (( ${#doomed[@]} == 0 )); then
        if (( ${#orphans[@]} == 0 )); then
            info 'Вложения  : удалять нечего - на все объекты ссылаются оставшиеся сессии.'
        else
            info "$(printf 'Вложения  : удалять нечего; осталось ничьих объектов %d на %s КБ - удалить их: -PruneOrphans' \
                "${#orphans[@]}" "$(orphan_size_kb)")"
        fi
    else
        freed=0
        gone=0
        for hash in "${doomed[@]}"; do
            [[ -z ${byName[$hash]-} ]] && continue
            objectPath=${byName[$hash]}
            should_process 'удалить вложение, которое не нужно оставшимся сессиям' "$objectPath" || continue
            size=$(stat -c %s -- "$objectPath" 2>/dev/null) || size=0
            if remove_path_with_retry "$objectPath"; then
                freed=$((freed + size))
                gone=$((gone + 1))
                info "$(printf 'вложение  : %s' "$objectPath")"
            else
                warn "не удалось удалить вложение $objectPath"
            fi
        done

        # подчистить опустевшие подкаталоги хранилища
        if ((gone > 0)); then
            find "$objectsRoot" -mindepth 1 -depth -type d -empty -delete 2>/dev/null || true
        fi

        info "$(printf 'Вложения  : удалено объектов %d, освобождено %s КБ' "$gone" \
            "$(awk -v bytes="$freed" 'BEGIN { printf "%.1f", bytes / 1024 }')")"

        if ((!PruneOrphans)) && (( ${#orphans[@]} > 0 )); then
            info "$(printf '            осталось ничьих объектов %d на %s КБ - удалить их: -PruneOrphans' \
                "${#orphans[@]}" "$(orphan_size_kb)")"
        fi
    fi
elif [[ -n $scanNote ]]; then
    warn "$scanNote"
fi

info "$(printf 'Готово. Удалено сессий: %d.' "$removed")"
