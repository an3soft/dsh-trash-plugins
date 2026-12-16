<#
.SYNOPSIS
    Удаляет сессии DeepSeek Harness из корзины (или архивные) вместе с их вложениями.

.DESCRIPTION
    Откуда берётся список на удаление:
      - корзина <DSH_HOME>\trash.json - сессии, помеченные из чата словом «в корзину»
        (навык trash-session). Это режим по умолчанию: -FromTrash включён, даже если
        файла корзины ещё нет;
      - -AllArchived - весь архив (global.archivedSessionIds), прежнее поведение;
      - -SessionId - явный список, независимо от корзины и архива;
      - -PruneOrphanAgents - вдобавок зависшие субагенты, у которых родитель уже удалён.
    Без -AllArchived или -SessionId удаляется ТОЛЬКО корзина - остальной архив не
    трогается. Корзину можно явно отключить: -FromTrash:$false (тогда чистится архив).
    Успешно удалённые id из корзины убираются.

    Что делает:
      1. сканирует логи сессий на ссылки к вложениям и на субагентов (внутри контейнера,
         до его остановки);
      2. останавливает контейнер с dsh (по умолчанию -ContainerName обязателен) и
         убеждается, что он остановлен;
      3. удаляет каталог каждой сессии (sessions\<bucket>\<session-id>) и её
         проекционный кэш storages\session_projcache\sessions\<session-id>.json -
         включая субагентов, а по -PruneOrphanAgents и зависших субагентов;
      4. вычищает id из global.archivedSessionIds, global.pinnedSessionIds и из
         sessionIds всех воркспейсов;
      5. пишет workspace.json без BOM (иначе JSON.parse в harness упадёт) и проверяет результат;
      6. удаляет вложения, на которые не ссылается ни одна оставшаяся сессия;
      7. возвращает контейнер в исходное состояние - в том числе если на шагах 2-6
         была ошибка. Был запущен - запустит снова, был остановлен - оставит
         остановленным (подняв его на время скана логов в пункте 1).

    Бэкапы. Перед правкой реестра скрипт делает копию
    storages\workspace.json.bak-yyyyMMdd-HHmmss. Копии копились бы с каждым запуском,
    поэтому после создания новой скрипт удаляет более старые и оставляет только
    последние -KeepBackups штук (по умолчанию две). Метка времени в имени сортируется
    как время, так что порядок копий не зависит от mtime.

    Субагенты. Субагентская сессия (origin = subagent) - отдельный лог, которого нет
    в реестре, поэтому при удалении родителя сама она не удаляется и остаётся
    «зависшей». По умолчанию (-WithSubagents = $true) скрипт удаляет их вместе с
    родителем - транзитивно, включая субагентов субагентов. Найти их можно только
    сканом логов, поэтому без успешного скана (нужен -ContainerName) удаление по
    умолчанию ОТМЕНЯЕТСЯ: скрипт выйдет с кодом 1, ничего не изменив. Явный отказ от
    субагентов - -WithSubagents:$false: тогда скрипт удалит только сами цели и
    сообщит, сколько субагентов останется. Форки не затрагиваются: у них тоже есть
    parentSession, но это самостоятельные сессии.

    Зависшие субагенты. Если родитель уже удалён (его каталога нет на диске), субагент
    никому не принадлежит, но продолжает занимать место и держать вложения. По
    умолчанию такие сессии не трогаются: их находит и удаляет только явный ключ
    -PruneOrphanAgents (аналог -PruneOrphans для картинок). Ключ тоже требует скана
    логов, то есть -ContainerName.

    Контейнер нужно останавливать потому, что работающий dsh держит session.lock и
    дописывает лог, а главное - держит workspace.json в памяти и перезаписывает файл
    целиком при любом изменении реестра, так что правка снаружи была бы потеряна.
    Без -ContainerName боевой запуск по умолчанию не выполняется (см. «Субагенты»):
    скрипт выйдет с кодом 1 и НЕ изменит workspace.json.

    Если хотя бы один каталог удалить не удалось, workspace.json НЕ изменяется.

    Вложения. Хранилище адресуется по sha256, то есть одинаковые файлы лежат в одном
    экземпляре, а форк сессии копирует транскрипт вместе со ссылками на те же объекты.
    Поэтому объект удаляется только тогда, когда на него ссылается хотя бы одна удаляемая
    сессия и при этом НИ ОДНА остающаяся. Объекты, на которые не ссылается никто, не
    трогаются: их не отличить от только что загруженного вложения, ссылка на которое
    ещё не попала в лог. Такие объекты удаляет только явный ключ -PruneOrphans.
    Ссылки ищутся в логах: лог - это поток zstd-кадров, и распаковывается он внутри
    контейнера (в Windows PowerShell своего zstd нет), поэтому чистка вложений работает
    только вместе с -ContainerName и только когда контейнер запущен. Если скан не удался
    хотя бы по одному логу, вложения не трогаются вообще.
    Ссылкой считается только строковое значение, целиком равное sha256:<64 hex> - так
    harness записывает attachmentId в поле. Хеш, процитированный в тексте сообщения или в
    выводе команды (например, когда кто-то распечатал список файлов хранилища), ссылкой не
    считается: иначе такая цитата в живой сессии навсегда защищала бы мусорный объект.

    Провайдер сессий. Всё перечисленное относится к штатному JSONL-провайдеру
    (@deepseek-ai/dsh-session-persistence-jsonl): лог - это файлы
    sessions\<bucket>\<session-id>\session[.vN].jsonl[.zstd]. Если профиль заменил его
    на опциональный SQLite-провайдер (@deepseek-ai/dsh-session-persistence-sqlite),
    логи лежат в одном файле <DSH_HOME>\.segments\sessions.sqlite, и скрипт для такого
    профиля НЕПРИМЕНИМ: скан логов не найдёт ни субагентов, ни ссылок на вложения, а
    удаление каталогов сессий не вычистит базу. Проверено на 0.2.2-rc.5 и 0.3.0-rc.3:
    версия формата сессий одна и та же (SESSION_FORMAT_VERSION = 4), имена логов, путь
    проекционного кэша (storages\session_projcache\sessions) и структура
    storages\workspace.json (домен workspace версии 2: global.archivedSessionIds,
    global.pinnedSessionIds, sessionIds воркспейсов) не менялись - миграции не требуют.

    В режиме -WhatIf скрипт ничего не меняет и docker не вызывает вообще: контейнер не
    опрашивается и не останавливается, вложения не сканируются - печатается только план
    по сессиям, реестру и старым копиям workspace.json.

    Подсессии. Субагенты по умолчанию удаляются вместе с родителем (-WithSubagents), а
    без успешного скана логов (нужен -ContainerName) удаление отменяется. Ничьи
    субагенты (родитель уже удалён) удаляются только по -PruneOrphanAgents. Форки -
    самостоятельные сессии: они удаляются, только если сами помечены в корзину, попали
    в архив или переданы в -SessionId.

.PARAMETER DshHome
    Каталог DSH_HOME - внутри него лежат profiles\, sessions\, storages\ и trash.json.
    Это каталог на два уровня выше profiles\web\cordis.patch.yml, который вы правили.

.PARAMETER ContainerName
    Имя или id контейнера с dsh. Нужен по умолчанию: без него нельзя найти субагентов,
    а удаление без них запрещено (-WithSubagents). Если указан, скрипт просканирует
    логи сессий, остановит контейнер перед удалением и вернёт его в исходное состояние
    после. Остановленный контейнер он поднимет на время скана (распаковать логи умеет
    только он) и снова остановит. Имя покажет: docker ps

.PARAMETER DockerExe
    Путь к docker, если его нет в PATH. По умолчанию 'docker'.

.PARAMETER StopTimeoutSeconds
    Сколько секунд ждать корректного завершения dsh при остановке. По умолчанию 30.

.PARAMETER KeepStopped
    Не запускать контейнер обратно, если он был запущен. По умолчанию он возвращается
    в то состояние, в котором был до запуска скрипта.

.PARAMETER KeepBackups
    Сколько копий workspace.json.bak-yyyyMMdd-HHmmss оставлять. По умолчанию 2 - две
    последние, всё, что старше, удаляется сразу после создания новой копии. Указывайте
    меньше, если копии делает что-то ещё, и больше, если нужна более длинная история.

.PARAMETER SessionId
    Явный список id вместо корзины и архива. Полезно, чтобы удалить конкретную сессию,
    ничего не помечая.

.PARAMETER FromTrash
    Чистить корзину <DSH_HOME>\trash.json (в неё сессию кладёт навык trash-session по
    слову «в корзину» в чате). Включено по умолчанию. Отключить: -FromTrash:$false -
    тогда скрипт чистит архив, как -AllArchived. Пустая корзина или отсутствующий файл -
    не ошибка, скрипт просто ничего не делает.

.PARAMETER AllArchived
    Чистить весь архив вместо корзины, даже если корзина существует. Перекрывает
    включённый по умолчанию -FromTrash; явно включать -FromTrash вместе с
    -AllArchived нельзя.

.PARAMETER WithSubagents
    Удалять вместе с сессией и её субагентов (транзитивно, включая субагентов
    субагентов). Включено по умолчанию, и вместе с ним включён запрет на удаление без
    скана логов: если состав субагентов неизвестен (нет -ContainerName, контейнер не
    запущен или лог не прочитался), боевой запуск отменяется. Отключить:
    -WithSubagents:$false - тогда скрипт удалит только сами цели, а субагентские
    сессии останутся: в реестре их нет, поэтому сами по себе они не удаляются и
    продолжают держать свои вложения. Форки при этом не затрагиваются - они
    самостоятельные сессии, хотя и несут parentSession.

.PARAMETER PruneOrphans
    Удалять ещё и объекты, на которые не ссылается ни одна сессия. По умолчанию такие
    объекты остаются: так же выглядит картинка, которую вставили в поле ввода, но ещё
    не отправили - она уже лежит в хранилище, а ссылка на неё появится только в
    отправленном сообщении. С этим ключом неотправленный черновик потеряет вложение.

.PARAMETER PruneOrphanAgents
    Удалять ещё и зависших субагентов - сессии с origin = subagent, у которых
    parentSession уже нет на диске (родитель удалён). По умолчанию такие сессии
    остаются; аналог -PruneOrphans для картинок. Вместе с ними удаляются их
    проекционный кэш и вложения, на которые не ссылается ни одна оставшаяся сессия.
    Требует -ContainerName: состав субагентов виден только из логов. Несовместим с
    -WithSubagents:$false. Синоним: -PruneOrphanSubagents.

.EXAMPLE
    # посмотреть, что будет удалено из корзины, ничего не меняя
    .\Clear-DshSessions.ps1 -DshHome 'F:\DSH\.dsh' -ContainerName dsh-container -WhatIf

.EXAMPLE
    # удалить то, что помечено «в корзину», вместе с субагентами и вернуть контейнер в работу
    .\Clear-DshSessions.ps1 -DshHome 'F:\DSH\.dsh' -ContainerName dsh-container

.EXAMPLE
    # то же плюс вычистить из хранилища объекты, на которые никто не ссылается
    .\Clear-DshSessions.ps1 -DshHome 'F:\DSH\.dsh' -ContainerName dsh-container -PruneOrphans

.EXAMPLE
    # заодно удалить зависших субагентов, у которых родитель уже удалён
    .\Clear-DshSessions.ps1 -DshHome 'F:\DSH\.dsh' -ContainerName dsh-container -PruneOrphanAgents

.EXAMPLE
    # вычистить весь архив, невзирая на корзину (прежнее поведение)
    .\Clear-DshSessions.ps1 -DshHome 'F:\DSH\.dsh' -ContainerName dsh-container -AllArchived

.EXAMPLE
    # явно не удалять субагентов (по умолчанию они удаляются вместе с родителем)
    .\Clear-DshSessions.ps1 -DshHome 'F:\DSH\.dsh' -ContainerName dsh-container -WithSubagents:$false

.EXAMPLE
    # удалить одну конкретную сессию, ничего не помечая, и не поднимать контейнер
    .\Clear-DshSessions.ps1 -DshHome 'F:\DSH\.dsh' -SessionId 'session-9963ddc2-8b15-4bd6-b8e1-5dffb6c8de38' -ContainerName dsh-container -KeepStopped

.NOTES
    Файл сохранён в UTF-8 С BOM. Windows PowerShell 5.1 читает .ps1 без BOM как ANSI
    (cp1251): кириллица превращается в кракозябры и скрипт не разбирается - ошибка вида
    «Непредвиденная лексема ...». Поэтому при правке файла BOM нужно сохранять, а
    пересохранять его лучше в UTF-8 with BOM (в VS Code: "UTF-8 with BOM").
#>
[CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'Medium')]
param(
    #[Parameter(Mandatory = $true)]
    [string]$DshHome = "F:\DSH\.dsh",

    [string[]]$SessionId,

    #[Parameter(Mandatory = $true)]
    [string]$ContainerName = "dsh-container",

    [string]$DockerExe = 'docker',

    [int]$StopTimeoutSeconds = 30,

    [switch]$KeepStopped,

    [ValidateRange(1, 100)]
    [int]$KeepBackups = 2,

    [switch]$PruneOrphans,

    [Alias('PruneOrphanSubagents')]
    [switch]$PruneOrphanAgents,

    [switch]$FromTrash = $true,

    [switch]$AllArchived,

    [switch]$WithSubagents = $true
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

if ($PruneOrphanAgents -and -not $WithSubagents) {
    throw '-PruneOrphanAgents несовместим с -WithSubagents:$false: удаление ничьих субагентов - это и есть удаление субагентов.'
}

# Path.Combine по одному сегменту за раз: 3-4 аргументные перегрузки есть в .NET Framework
# (Windows PowerShell 5.1), 5+ - только в .NET Core.
function Join-Parts {
    param([string]$Base, [string[]]$Parts)
    $path = $Base
    foreach ($part in $Parts) { $path = [System.IO.Path]::Combine($path, $part) }
    return $path
}

# На Windows файл может на секунду остаться занятым индексатором или антивирусом.
function Remove-PathWithRetry {
    param([string]$Path, [int]$Attempts = 3, [int]$DelayMs = 1500)
    for ($i = 1; $i -le $Attempts; $i++) {
        try {
            Remove-Item -LiteralPath $Path -Recurse -Force -ErrorAction Stop
            return
        }
        catch {
            if ($i -eq $Attempts) { throw }
            Start-Sleep -Milliseconds $DelayMs
        }
    }
}

function Invoke-Docker {
    param([string[]]$Arguments, [switch]$AllowFailure)
    $output = & $DockerExe @Arguments 2>&1
    $code = $LASTEXITCODE
    $text = ($output | Out-String).Trim()
    if ($code -ne 0 -and -not $AllowFailure) {
        throw ("{0} {1} - код возврата {2}: {3}" -f $DockerExe, ($Arguments -join ' '), $code, $text)
    }
    return [pscustomobject]@{ ExitCode = $code; Output = $text }
}

# Бэкапы workspace.json (workspace.json.bak-yyyyMMdd-HHmmss) копятся с каждым запуском.
# Оставляем только последние N: метка времени в имени сортируется как время, поэтому
# порядок не зависит от mtime - его меняют копирование, rsync и восстановление из архива.
# Ошибки удаления не прерывают работу: старая копия - не повод не чистить сессии.
function Remove-OldWorkspaceBackups {
    [CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'Low')]
    param(
        [Parameter(Mandatory = $true)][string]$WorkspacePath,
        [Parameter(Mandatory = $true)][int]$Keep,

        # Только что созданная (или запланированная в -WhatIf) копия. Она всегда считается
        # самой свежей и не удаляется, даже если часы ушли назад и метка времени в её имени
        # оказалась старше остальных: это единственная копия состояния ДО правки реестра.
        [string]$Newest
    )

    $dir  = [System.IO.Path]::GetDirectoryName($WorkspacePath)
    $mask = [System.IO.Path]::GetFileName($WorkspacePath) + '.bak-*'

    $newestName = $null
    $all        = New-Object 'System.Collections.Generic.List[object]'
    if ($Newest) {
        $newestName = [System.IO.Path]::GetFileName($Newest)
        $all.Add([pscustomobject]@{ Name = $newestName; FullName = $Newest })
    }
    foreach ($file in @(Get-ChildItem -LiteralPath $dir -Filter $mask -File -ErrorAction SilentlyContinue |
            Where-Object { -not $newestName -or $_.Name -ne $newestName } |
            Sort-Object -Property Name -Descending)) {
        $all.Add($file)
    }

    $excess = @($all | Select-Object -Skip $Keep)

    if ($excess.Count -eq 0) {
        if ($all.Count -gt 0) {
            Write-Host ("Бэкапы    : {0} шт., оставляю все (не больше {1})." -f $all.Count, $Keep)
        }
        return
    }

    $gone = 0
    foreach ($file in $excess) {
        if ($PSCmdlet.ShouldProcess($file.FullName, ("удалить старый бэкап workspace.json, оставив последние {0}" -f $Keep))) {
            try {
                Remove-PathWithRetry -Path $file.FullName
                $gone++
            }
            catch {
                Write-Warning ("не удалось удалить старый бэкап {0}: {1}" -f $file.FullName, $_.Exception.Message)
            }
        }
    }

    if ($gone -gt 0) {
        Write-Host ("Бэкапы    : удалено старых копий {0}, оставлено {1}." -f $gone, ($all.Count - $gone))
    }
}

# Сканирует логи сессий и печатает ссылки на вложения. Выполняется внутри контейнера
# (node + zlib.zstdDecompressSync), только читает файлы - поэтому до остановки.
$NodeScan = @'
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
'@

if (-not (Test-Path -LiteralPath $DshHome -PathType Container)) {
    throw "DSH_HOME не найден: $DshHome"
}
$dshRoot = (Resolve-Path -LiteralPath $DshHome).ProviderPath

$workspaceJson = Join-Parts $dshRoot @('storages', 'workspace.json')
$sessionsRoot  = Join-Parts $dshRoot @('sessions')
$projRoot      = Join-Parts $dshRoot @('storages', 'session_projcache', 'sessions')

# Хранилище вложений: по умолчанию <DSH_HOME>\attachments, но конфигом attachment-local
# оно может быть уведено в сторону (в вашем случае <DSH_HOME>\attachments-home).
$objectsRoot = $null
foreach ($candidate in @(
        (Join-Parts $dshRoot @('attachments-home', 'attachments', 'v1', 'objects')),
        (Join-Parts $dshRoot @('attachments', 'v1', 'objects')))) {
    if (-not $objectsRoot -and (Test-Path -LiteralPath $candidate)) { $objectsRoot = $candidate }
}

foreach ($required in @($workspaceJson, $sessionsRoot)) {
    if (-not (Test-Path -LiteralPath $required)) {
        throw "Не похоже на DSH_HOME: нет $required"
    }
}

Write-Host ("DSH_HOME  : {0}" -f $dshRoot)

# ---------------------------------------------------------------- контейнер
# В -WhatIf реального удаления не будет, поэтому контейнер не трогаем и даже не опрашиваем.
$whatIfMode = [bool]$WhatIfPreference
$containerWasRunning = $false
$manageContainer = $false
$weStartedContainer = $false   # подняли его сами только ради скана логов
$containerUp = $false          # запущен ли он сейчас

if ($whatIfMode) {
    if ($ContainerName) {
        Write-Host ("Контейнер : {0} - в -WhatIf не опрашивается; в боевом запуске будет остановлен и запущен." -f $ContainerName)
    }
    else {
        Write-Host 'Контейнер : в -WhatIf не опрашивается.'
    }
}
elseif ($ContainerName) {
    $manageContainer = $true
    if (-not (Get-Command $DockerExe -ErrorAction SilentlyContinue)) {
        throw ("не найден '{0}'. Если Docker Desktop не в PATH, укажите полный путь: -DockerExe 'C:\Program Files\Docker\Docker\resources\bin\docker.exe'" -f $DockerExe)
    }
    $probe = Invoke-Docker -Arguments @('inspect', '-f', '{{.State.Running}}', $ContainerName) -AllowFailure
    if ($probe.ExitCode -ne 0) {
        throw ("контейнер '{0}' не найден: {1}. Список: {2} ps -a" -f $ContainerName, $probe.Output, $DockerExe)
    }
    $containerWasRunning = ($probe.Output -eq 'true')
    $containerUp = $containerWasRunning
    $stateText = 'остановлен'
    if ($containerWasRunning) { $stateText = 'запущен' }
    Write-Host ("Контейнер : {0} - {1}" -f $ContainerName, $stateText)
}
else {
    Write-Host 'Контейнер : не указан (-ContainerName) - считаю, что dsh уже остановлен вручную.'
    if (Get-Command $DockerExe -ErrorAction SilentlyContinue) {
        $ps = Invoke-Docker -Arguments @('ps', '--format', '{{.ID}}  {{.Names}}  {{.Image}}') -AllowFailure
        if ($ps.ExitCode -eq 0 -and $ps.Output) {
            Write-Host 'Запущенные контейнеры (нужный передайте в -ContainerName):'
            foreach ($line in ($ps.Output -split "`n")) { Write-Host ("   " + $line.Trim()) }
        }
    }
}

# ---------------------------------------------------------------- цели
$raw   = [System.IO.File]::ReadAllText($workspaceJson)
$state = $raw | ConvertFrom-Json

# Корзина: список сессий, помеченных к удалению из чата (навык trash-session).
# Формат - массив; элемент либо строка с id, либо объект с полем sessionId.
$trashJson = Join-Parts $dshRoot @('trash.json')
$trashRaw  = @()
$trashIds  = @()
if (Test-Path -LiteralPath $trashJson -PathType Leaf) {
    try {
        $parsed = ([System.IO.File]::ReadAllText($trashJson)) | ConvertFrom-Json
        $trashRaw = @($parsed)
        foreach ($item in $trashRaw) {
            if ($null -eq $item) { continue }
            if ($item -is [string]) { $trashIds += [string]$item }
            elseif ($item.PSObject.Properties.Name -contains 'sessionId') { $trashIds += [string]$item.sessionId }
        }
        $trashIds = @($trashIds | Where-Object { $_ } | Select-Object -Unique)
    }
    catch {
        throw ("корзина $trashJson не читается как JSON: {0}" -f $_.Exception.Message)
    }
}

if ($PSBoundParameters.ContainsKey('FromTrash') -and $FromTrash -and $AllArchived) {
    throw 'Укажите что-то одно: -FromTrash или -AllArchived (по умолчанию -FromTrash включён).'
}

$trashExists = Test-Path -LiteralPath $trashJson -PathType Leaf
# По умолчанию чистим корзину: -FromTrash включён. Архив - только по -AllArchived
# или при явном -FromTrash:$false.
$useTrash = $false
if ($PSBoundParameters.ContainsKey('SessionId') -and $SessionId) { $useTrash = $false }
elseif ($AllArchived) { $useTrash = $false }
elseif ($FromTrash) { $useTrash = $true }
else { $useTrash = $false }

$targets = @()
if ($PSBoundParameters.ContainsKey('SessionId') -and $SessionId) {
    $targets = @($SessionId)
    Write-Host 'Источник  : -SessionId (явный список)'
}
elseif ($useTrash) {
    $targets = @($trashIds)
    if ($trashExists) {
        Write-Host ("Источник  : корзина {0}" -f $trashJson)
    }
    else {
        Write-Host ("Источник  : корзина {0} (файла нет)" -f $trashJson)
    }
}
else {
    if (($state.PSObject.Properties.Name -contains 'global') -and $state.global) {
        $targets = @($state.global.archivedSessionIds)
    }
    if ($AllArchived) {
        if ($trashExists) {
            Write-Host 'Источник  : весь архив (-AllArchived) - корзина проигнорирована'
        }
        else {
            Write-Host 'Источник  : весь архив (-AllArchived)'
        }
    }
    else {
        Write-Host 'Источник  : весь архив (-FromTrash:$false)'
    }
}
$targets = @($targets | Where-Object { $_ } | ForEach-Object { [string]$_ } | Select-Object -Unique)

if ($targets.Count -eq 0 -and -not $PruneOrphans -and -not $PruneOrphanAgents) {
    if ($useTrash) {
        if ($trashExists) {
            Write-Host 'Корзина пуста - чистить нечего.'
        }
        else {
            Write-Host ("Корзина не найдена: {0} - чистить нечего." -f $trashJson)
        }
        Write-Host 'Пометить сессию: напишите «в корзину» в её чате. Удалить весь архив: -AllArchived'
    }
    else {
        Write-Host 'Архивных сессий нет - чистить нечего.'
        Write-Host 'Вычистить из хранилища объекты, на которые никто не ссылается: -PruneOrphans'
    }
    Write-Host 'Удалить зависших субагентов (родитель уже удалён): -PruneOrphanAgents -ContainerName <имя>'
    return
}

if ($targets.Count -gt 0) {
    Write-Host ("Целей     : {0}" -f $targets.Count)
    foreach ($sid in $targets) { Write-Host ("   - {0}" -f $sid) }
}

# каталог сессии называется ровно как её id и лежит в бакете по рабочему каталогу.
# Берём только каталоги с логом сессии (или с session.lock на POSIX): сам бакет
# вложенным каталогом тоже попадает в -Recurse, но сессией не является.
$sessionLogPattern = '^session(\.v[1-9][0-9]*)?\.jsonl(\.zstd)?$'
$sessionDirs = @{}
foreach ($d in @(Get-ChildItem -LiteralPath $sessionsRoot -Directory -Recurse -ErrorAction SilentlyContinue)) {
    if ($sessionDirs.ContainsKey($d.Name)) { continue }
    $isSessionDir = Test-Path -LiteralPath (Join-Parts $d.FullName @('session.lock'))
    if (-not $isSessionDir) {
        foreach ($f in @(Get-ChildItem -LiteralPath $d.FullName -File -ErrorAction SilentlyContinue)) {
            if ($f.Name -match $sessionLogPattern) { $isSessionDir = $true; break }
        }
    }
    if ($isSessionDir) { $sessionDirs[$d.Name] = $d.FullName }
}

# ---------------------------------------------------------------- ссылки на вложения
# Хеш -> сессии, в логах которых он встречается. Скан идёт до остановки контейнера.
$attachmentRefs = @{}
$scanOk   = $false
$scanNote = ''

# Логи сессий распаковываются внутри контейнера, поэтому остановленный контейнер
# приходится поднять на время скана. В конце скрипт вернёт его в исходное состояние:
# если он был остановлен - останется остановленным.
if ($manageContainer -and -not $containerWasRunning -and -not $whatIfMode) {
    if ($PSCmdlet.ShouldProcess($ContainerName, ("поднять контейнер на время скана: {0} start {1}" -f $DockerExe, $ContainerName))) {
        # Не поднялся - не беда только для вложений. Субагентов без скана не найти,
        # поэтому боевой запуск по умолчанию будет отменён (см. проверку ниже).
        $start = Invoke-Docker -Arguments @('start', $ContainerName) -AllowFailure
        if ($start.ExitCode -ne 0) {
            Write-Warning ("не удалось поднять контейнер для скана логов: {0}" -f $start.Output)
        }
        else {
            $weStartedContainer = $true
            for ($i = 1; $i -le 40; $i++) {
                $now = Invoke-Docker -Arguments @('inspect', '-f', '{{.State.Running}}', $ContainerName) -AllowFailure
                if ($now.ExitCode -eq 0 -and $now.Output -eq 'true') { $containerUp = $true; break }
                Start-Sleep -Milliseconds 500
            }
            if ($containerUp) { Write-Host 'Контейнер поднят на время скана.' }
            else { Write-Host 'Контейнер не удалось поднять для скана логов.' }
        }
    }
}

if ($whatIfMode) {
    Write-Host 'Вложения  : в -WhatIf не сканируются; в боевом запуске удаляются только те, что не нужны оставшимся сессиям.'
    if ($WithSubagents) {
        if ($ContainerName) {
            Write-Host 'Субагенты : в -WhatIf состав субагентов неизвестен (нужен скан логов) - в боевом запуске они будут добавлены к удаляемым.'
        }
        else {
            Write-Host 'Субагенты : без -ContainerName боевой запуск будет отменён - состав субагентов неизвестен, а удалять без них запрещено.'
        }
    }
    if ($PruneOrphanAgents) {
        Write-Host 'Ничьи агенты: в -WhatIf не ищутся (нужен скан логов) - в боевом запуске они будут добавлены к удаляемым.'
    }
}
elseif (-not $manageContainer) {
    $scanNote = 'логи не просканированы: не указан -ContainerName'
}
elseif (-not $containerUp) {
    $scanNote = 'логи не просканированы: контейнер не запущен, а распаковка логов выполняется внутри него'
}
else {
    $scanOut  = $NodeScan | & $DockerExe exec -i $ContainerName node - 2>&1
    $scanCode = $LASTEXITCODE

    $refs     = @{}
    $sessions = New-Object 'System.Collections.Generic.List[string]'
    $errors   = New-Object 'System.Collections.Generic.List[string]'
    $subagentParents = @{}
    $loose    = 0

    foreach ($line in @($scanOut)) {
        $text  = ([string]$line).Trim()
        $parts = $text -split "`t"
        if ($parts.Count -eq 2 -and $parts[0] -eq 'SESSION') {
            $sessions.Add($parts[1])
        }
        elseif ($parts.Count -eq 3 -and $parts[0] -eq 'REF') {
            if (-not $refs.ContainsKey($parts[2])) {
                $refs[$parts[2]] = New-Object 'System.Collections.Generic.HashSet[string]'
            }
            [void]$refs[$parts[2]].Add($parts[1])
        }
        elseif ($parts.Count -eq 3 -and $parts[0] -eq 'ERROR') {
            $errors.Add(("{0}: {1}" -f $parts[1], $parts[2]))
        }
        elseif ($parts.Count -eq 3 -and $parts[0] -eq 'LOOSE') {
            $loose += [int]$parts[2]
        }
        elseif ($parts.Count -eq 3 -and $parts[0] -eq 'SUB') {
            $subagentParents[$parts[1]] = $parts[2]
        }
    }

    $unknown = @($sessions | Where-Object { -not $sessionDirs.ContainsKey($_) })
    # Каталог без разобранного лога - это либо повреждённый лог, либо старое
    # поколение, которого нет в контейнере. Такую сессию нельзя считать
    # просканированной: её субагенты и вложения остались бы неизвестны.
    $scanned = New-Object 'System.Collections.Generic.HashSet[string]'
    foreach ($sid in $sessions) { [void]$scanned.Add($sid) }
    $missingLogs = @($sessionDirs.Keys | Where-Object { -not $scanned.Contains($_) } | Sort-Object)

    if ($scanCode -ne 0 -or $errors.Count -gt 0) {
        $detail = $errors -join '; '
        if (-not $detail) { $detail = ("код возврата {0}: {1}" -f $scanCode, (($scanOut | Out-String).Trim())) }
        $scanNote = ("скан логов не удался ({0})" -f $detail)
    }
    elseif ($sessions.Count -eq 0) {
        $scanNote = 'логов сессий внутри контейнера не найдено'
    }
    elseif ($unknown.Count -gt 0) {
        $scanNote = ("контейнер читает другой DSH_HOME: эти сессии не найдены на диске ({0})" -f ($unknown -join ', '))
    }
    elseif ($missingLogs.Count -gt 0) {
        $scanNote = ("не удалось прочитать логи сессий: {0}" -f ($missingLogs -join ', '))
    }
    else {
        $attachmentRefs = $refs
        $scanOk = $true
        Write-Host ("Вложения  : просканировано сессий {0}, ссылок на вложения {1}" -f $sessions.Count, $refs.Count)
        if ($loose -gt 0) {
            Write-Host ("            в {0} строках лог не разобрался как JSON - там искали по тексту" -f $loose)
        }
        if (-not $objectsRoot) {
            $scanNote = 'хранилище вложений не найдено - чистить нечего'
        }
    }
}

# ---------------------------------------------------------------- субагенты
# Субагент - отдельная сессия со своим логом. Когда удаляют родителя, сам он не
# удаляется: в реестре его нет, зацепить нечем. Считаем его частью дерева только
# по явному признаку origin === "subagent" (у форков тоже есть parentSession, но
# они самостоятельные сессии, и трогать их нельзя) и только транзитивно.
if ($scanOk) {
    # Кого накрывает удаление целей: сами цели и все их субагенты (транзитивно).
    $covered = New-Object 'System.Collections.Generic.HashSet[string]'
    foreach ($sid in $targets) { [void]$covered.Add($sid) }
    $grew = $true
    while ($grew) {
        $grew = $false
        foreach ($child in @($subagentParents.Keys)) {
            if (-not $covered.Contains($child) -and $covered.Contains($subagentParents[$child])) {
                [void]$covered.Add($child)
                $grew = $true
            }
        }
    }

    # Ничьи субагенты: родителя уже нет на диске (его каталог удалён), и удаление
    # целей их не накрывает. Такие сессии не принадлежат ни одной живой сессии, но
    # занимают место и держат вложения.
    $orphanSeeds = @($subagentParents.Keys | Where-Object {
            -not $sessionDirs.ContainsKey($subagentParents[$_]) -and -not $covered.Contains($_)
        } | Sort-Object)

    if ($orphanSeeds.Count -gt 0) {
        # Потомки ничьих субагентов тоже ничьи: считаем всё дерево.
        $orphanTree = New-Object 'System.Collections.Generic.HashSet[string]'
        foreach ($sid in $covered) { [void]$orphanTree.Add($sid) }
        foreach ($sid in $orphanSeeds) { [void]$orphanTree.Add($sid) }
        $grew = $true
        while ($grew) {
            $grew = $false
            foreach ($child in @($subagentParents.Keys)) {
                if (-not $orphanTree.Contains($child) -and $orphanTree.Contains($subagentParents[$child])) {
                    [void]$orphanTree.Add($child)
                    $grew = $true
                }
            }
        }
        $orphanAgents = @($orphanTree | Where-Object { -not $covered.Contains($_) } | Sort-Object)
    }
    else {
        $orphanAgents = @()
    }

    if ($PruneOrphanAgents -and $orphanAgents.Count -gt 0) {
        $targets = @($targets + $orphanAgents)
        $covered = $orphanTree
        Write-Host ("Ничьи агенты: к удалению добавлено {0} шт. (субагенты без родителя и их потомки)" -f $orphanAgents.Count)
        foreach ($sid in $orphanAgents) {
            Write-Host ("   + {0}  (родитель {1})" -f $sid, $subagentParents[$sid])
        }
    }
    elseif ($orphanAgents.Count -gt 0) {
        Write-Host ("Ничьи агенты: без родителя {0} шт. - удалить их: -PruneOrphanAgents" -f $orphanAgents.Count)
    }
    elseif ($PruneOrphanAgents) {
        Write-Host 'Ничьи агенты: субагентов без родителя не найдено.'
    }

    $extra = @($covered | Where-Object { $targets -notcontains $_ })
    if ($extra.Count -gt 0) {
        if ($WithSubagents) {
            $targets = @($targets + $extra)
            Write-Host ("Субагенты : к удалению добавлено {0}" -f $extra.Count)
            foreach ($sid in $extra) { Write-Host ("   + {0}" -f $sid) }
        }
        else {
            Write-Host ("Субагенты : у удаляемых сессий есть субагенты ({0} шт.) - они останутся и будут держать свои вложения" -f $extra.Count)
            Write-Host '            удалить их вместе с родителем: -WithSubagents:$true'
        }
    }
}
elseif ($WithSubagents -and -not $whatIfMode) {
    Write-Warning 'субагенты не будут удалены: состав субагентов неизвестен без скана логов'
}

$stoppedByUs = $false
try {
    # ------------------------------------------------------------ запрет удаления без субагентов
    # Раньше скрипт молча удалял только саму сессию, если не мог просканировать логи.
    # Из-за этого после каждого такого запуска оставались зависшие субагенты, которых
    # уже нечем зацепить. Теперь по умолчанию удаление без успешного скана запрещено:
    # отказ от субагентов должен быть явным (-WithSubagents:$false).
    $needsAgentScan = $WithSubagents -and ($targets.Count -gt 0 -or $PruneOrphanAgents)
    if (-not $whatIfMode -and $needsAgentScan -and -not $scanOk) {
        $why = $scanNote
        if (-not $why) { $why = 'логи сессий не просканированы' }
        $message = ("Удаление отменено: состав субагентов неизвестен - {0}. " -f $why) +
            'По умолчанию сессия удаляется вместе с субагентами и их вложениями, поэтому без скана логов ' +
            'удалять нельзя: иначе останутся зависшие субагенты. ' +
            'Передайте -ContainerName (контейнер должен быть доступен), чтобы скрипт просканировал логи.'
        if (-not $PruneOrphanAgents) {
            $message += ' Если субагенты должны остаться - явный отказ: -WithSubagents:$false.'
        }
        throw $message
    }

    # ------------------------------------------------------------ бэкап
    # Копия нужна только если будет переписан реестр. Субагенты и ничьи агенты уже
    # добавлены к целям, поэтому здесь видно окончательное число удаляемых сессий.
    $stamp  = Get-Date -Format 'yyyyMMdd-HHmmss'
    $backup = "$workspaceJson.bak-$stamp"
    if ($targets.Count -gt 0 -and $PSCmdlet.ShouldProcess($workspaceJson, "создать резервную копию $backup")) {
        Copy-Item -LiteralPath $workspaceJson -Destination $backup -Force
        Write-Host ("Бэкап     : {0}" -f $backup)
    }
    # Копии не должны копиться: держим только последние -KeepBackups. Новая копия уже
    # создана; в -WhatIf её ещё нет, но в плане она тоже самая свежая - иначе план
    # разъедется с боевым запуском на одну копию.
    if ($targets.Count -gt 0) {
        $pruneArgs = @{ WorkspacePath = $workspaceJson; Keep = $KeepBackups }
        if ($whatIfMode -or (Test-Path -LiteralPath $backup)) { $pruneArgs['Newest'] = $backup }
        Remove-OldWorkspaceBackups @pruneArgs
    }

    # ------------------------------------------------------------ остановка контейнера
    # Останавливаем и тот случай, когда мы сами подняли его ради скана.
    if ($manageContainer -and ($containerWasRunning -or $weStartedContainer)) {
        if ($PSCmdlet.ShouldProcess($ContainerName, ("остановить контейнер: {0} stop -t {1} {2}" -f $DockerExe, $StopTimeoutSeconds, $ContainerName))) {
            [void](Invoke-Docker -Arguments @('stop', '-t', "$StopTimeoutSeconds", $ContainerName))
            $stoppedByUs = $true

            $after = Invoke-Docker -Arguments @('inspect', '-f', '{{.State.Running}}', $ContainerName) -AllowFailure
            if ($after.ExitCode -ne 0 -or $after.Output -ne 'false') {
                throw ("контейнер '{0}' всё ещё запущен после docker stop - удаление отменено" -f $ContainerName)
            }
            Write-Host 'Контейнер остановлен.'
        }
    }

    # ------------------------------------------------------------ удаление файлов
    $failed  = New-Object 'System.Collections.Generic.List[string]'
    $removed = New-Object 'System.Collections.Generic.List[string]'

    foreach ($sid in $targets) {
        if ($sessionDirs.ContainsKey($sid)) {
            $dir = $sessionDirs[$sid]
            if ($PSCmdlet.ShouldProcess($dir, 'удалить каталог сессии')) {
                try {
                    Remove-PathWithRetry -Path $dir
                    $removed.Add($sid)
                    Write-Host ("удалено   : {0}" -f $dir)
                }
                catch {
                    $failed.Add($sid)
                    Write-Warning ("не удалось удалить {0}: {1}" -f $dir, $_.Exception.Message)
                }
            }
        }
        else {
            Write-Warning ("каталог сессии не найден (уже удалён?): {0}" -f $sid)
        }

        $proj = Join-Parts $projRoot @("$sid.json")
        if (Test-Path -LiteralPath $proj) {
            if ($PSCmdlet.ShouldProcess($proj, 'удалить проекционный кэш')) {
                try {
                    Remove-PathWithRetry -Path $proj
                    Write-Host ("удалено   : {0}" -f $proj)
                }
                catch {
                    $failed.Add($sid)
                    Write-Warning ("не удалось удалить {0}: {1}" -f $proj, $_.Exception.Message)
                }
            }
        }
    }

    if ($failed.Count -gt 0) {
        throw ("Не удалось удалить: {0}. workspace.json НЕ изменён. Если контейнер запущен - передайте -ContainerName." -f ($failed -join ', '))
    }

    # ------------------------------------------------------------ чистка ссылок
    $set = New-Object 'System.Collections.Generic.HashSet[string]'
    foreach ($sid in $targets) { [void]$set.Add($sid) }

    # При пустом наборе целей (-PruneOrphans без архива) реестр не трогаем вовсе.
    if ($targets.Count -gt 0) {

    function Remove-TargetIds {
        param($List)
        $kept = @()
        foreach ($item in @($List)) {
            if ($item -and -not $set.Contains([string]$item)) { $kept += [string]$item }
        }
        return , $kept            # запятая сохраняет массив при возврате
    }

    $hasGlobal = ($state.PSObject.Properties.Name -contains 'global') -and $state.global
    if ($hasGlobal) {
        foreach ($prop in @('archivedSessionIds', 'pinnedSessionIds')) {
            if ($state.global.PSObject.Properties.Name -contains $prop) {
                $state.global.$prop = Remove-TargetIds $state.global.$prop
            }
        }
    }

    $hasTables = ($state.PSObject.Properties.Name -contains 'tables') -and $state.tables
    if ($hasTables -and ($state.tables.PSObject.Properties.Name -contains 'workspaces')) {
        foreach ($w in $state.tables.workspaces.PSObject.Properties) {
            if ($w.Value.PSObject.Properties.Name -contains 'sessionIds') {
                $w.Value.sessionIds = Remove-TargetIds $w.Value.sessionIds
            }
        }
    }

    # ------------------------------------------------------------ запись + проверка
    $json = $state | ConvertTo-Json -Depth 100

    if ($PSCmdlet.ShouldProcess($workspaceJson, 'записать очищенный реестр')) {
        $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
        [System.IO.File]::WriteAllText($workspaceJson, $json + "`n", $utf8NoBom)

        $text = [System.IO.File]::ReadAllText($workspaceJson)
        if ($text.Length -gt 0 -and [int][char]$text[0] -eq 0xFEFF) {
            throw "workspace.json записан с BOM - восстановите из $backup"
        }

        $check = $text | ConvertFrom-Json
        $left  = @()
        if ($check.global) {
            $left += @($check.global.archivedSessionIds)
            $left += @($check.global.pinnedSessionIds)
        }
        if ($check.tables -and ($check.tables.PSObject.Properties.Name -contains 'workspaces')) {
            foreach ($w in $check.tables.workspaces.PSObject.Properties) {
                if ($w.Value.PSObject.Properties.Name -contains 'sessionIds') { $left += @($w.Value.sessionIds) }
            }
        }
        $still = @($left | Where-Object { $_ -and $set.Contains([string]$_) })
        if ($still.Count -gt 0) {
            throw ("В workspace.json остались ссылки: {0} - восстановите из {1}" -f ($still -join ', '), $backup)
        }

        # Список из одного элемента не должен схлопнуться в скаляр: на этом спотыкается
        # ConvertTo-Json в Windows PowerShell 5.1, а harness ждёт именно массив.
        $shapeProblems = @()
        if ($check.global) {
            foreach ($prop in @('archivedSessionIds', 'pinnedSessionIds')) {
                if (($check.global.PSObject.Properties.Name -contains $prop) -and ($check.global.$prop -isnot [System.Array])) {
                    $shapeProblems += "global.$prop"
                }
            }
        }
        if ($check.tables -and ($check.tables.PSObject.Properties.Name -contains 'workspaces')) {
            foreach ($w in $check.tables.workspaces.PSObject.Properties) {
                if (($w.Value.PSObject.Properties.Name -contains 'sessionIds') -and ($w.Value.sessionIds -isnot [System.Array])) {
                    $shapeProblems += "sessionIds($($w.Name))"
                }
            }
        }
        if ($shapeProblems.Count -gt 0) {
            throw ("Список превратился в скаляр: {0} - восстановите из {1}" -f ($shapeProblems -join ', '), $backup)
        }
        Write-Host 'workspace.json очищен и проверен.'
    }

    }   # конец блока «есть цели»

    # ------------------------------------------------------------ корзина
    # Удалённые id из корзины убираем, чтобы она не копила мёртвые записи.
    if ($trashExists -and $targets.Count -gt 0) {
        $kept = @()
        $dropped = 0
        foreach ($item in $trashRaw) {
            $id = $null
            if ($item -is [string]) { $id = [string]$item }
            elseif ($item -and ($item.PSObject.Properties.Name -contains 'sessionId')) { $id = [string]$item.sessionId }
            if ($id -and $targets -contains $id) { $dropped++ }
            else { $kept += $item }
        }
        if ($dropped -gt 0) {
            if ($PSCmdlet.ShouldProcess($trashJson, 'убрать удалённые сессии из корзины')) {
                # -InputObject сохраняет массив из одного элемента массивом
                $trashText = '[]'
                if ($kept.Count -gt 0) { $trashText = ConvertTo-Json -InputObject @($kept) -Depth 10 }
                $utf8NoBomTrash = New-Object System.Text.UTF8Encoding($false)
                [System.IO.File]::WriteAllText($trashJson, $trashText + "`n", $utf8NoBomTrash)
                Write-Host ("Корзина   : убрано записей {0}, осталось {1}" -f $dropped, $kept.Count)
            }
        }
    }

    # ------------------------------------------------------------ вложения
    if ($scanOk -and $objectsRoot) {
        $doomed = New-Object 'System.Collections.Generic.List[string]'
        foreach ($hash in $attachmentRefs.Keys) {
            $onlyTargets = $true
            foreach ($user in $attachmentRefs[$hash]) {
                if ($targets -notcontains $user) { $onlyTargets = $false; break }
            }
            if ($onlyTargets) { $doomed.Add($hash) }
        }

        $byName = @{}
        foreach ($file in @(Get-ChildItem -LiteralPath $objectsRoot -Recurse -File -ErrorAction SilentlyContinue)) {
            if (-not $byName.ContainsKey($file.Name)) { $byName[$file.Name] = $file.FullName }
        }

        # Сироты: файлы, на которые не ссылается ни одна сессия. По умолчанию не трогаем -
        # так выглядит и только что вставленная в поле ввода картинка: она уже загружена в
        # хранилище, но ссылка появится лишь после отправки сообщения.
        $orphans = @()
        foreach ($name in $byName.Keys) {
            if (-not $attachmentRefs.ContainsKey($name)) { $orphans += $name }
        }
        if ($PruneOrphans) {
            foreach ($hash in $orphans) { if (-not $doomed.Contains($hash)) { $doomed.Add($hash) } }
        }

        if ($doomed.Count -eq 0) {
            if ($orphans.Count -eq 0) {
                Write-Host 'Вложения  : удалять нечего - на все объекты ссылаются оставшиеся сессии.'
            }
            else {
                $orphanSize = 0
                foreach ($hash in $orphans) {
                    $size = (Get-Item -LiteralPath $byName[$hash] -ErrorAction SilentlyContinue).Length
                    if ($size) { $orphanSize += $size }
                }
                Write-Host ("Вложения  : удалять нечего; осталось ничьих объектов {0} на {1:N1} КБ - удалить их: -PruneOrphans" -f $orphans.Count, ($orphanSize / 1KB))
            }
        }
        else {
            $freed = 0
            $gone  = 0
            foreach ($hash in $doomed) {
                if (-not $byName.ContainsKey($hash)) { continue }
                $objectPath = $byName[$hash]
                if ($PSCmdlet.ShouldProcess($objectPath, 'удалить вложение, которое не нужно оставшимся сессиям')) {
                    try {
                        $size = (Get-Item -LiteralPath $objectPath -ErrorAction SilentlyContinue).Length
                        if (-not $size) { $size = 0 }
                        Remove-PathWithRetry -Path $objectPath
                        $freed += $size
                        $gone++
                        Write-Host ("вложение  : {0}" -f $objectPath)
                    }
                    catch {
                        Write-Warning ("не удалось удалить вложение {0}: {1}" -f $objectPath, $_.Exception.Message)
                    }
                }
            }

            # подчистить опустевшие подкаталоги хранилища
            if ($gone -gt 0) {
                $dirs = @(Get-ChildItem -LiteralPath $objectsRoot -Directory -Recurse -ErrorAction SilentlyContinue |
                    Sort-Object -Property { $_.FullName.Length } -Descending)
                foreach ($dir in $dirs) {
                    if (@(Get-ChildItem -LiteralPath $dir.FullName -Force -ErrorAction SilentlyContinue).Count -eq 0) {
                        Remove-Item -LiteralPath $dir.FullName -Force -ErrorAction SilentlyContinue
                    }
                }
            }

            Write-Host ("Вложения  : удалено объектов {0}, освобождено {1:N1} КБ" -f $gone, ($freed / 1KB))

            if (-not $PruneOrphans -and $orphans.Count -gt 0) {
                $orphanSize = 0
                foreach ($hash in $orphans) {
                    $size = (Get-Item -LiteralPath $byName[$hash] -ErrorAction SilentlyContinue).Length
                    if ($size) { $orphanSize += $size }
                }
                Write-Host ("            осталось ничьих объектов {0} на {1:N1} КБ - удалить их: -PruneOrphans" -f $orphans.Count, ($orphanSize / 1KB))
            }
        }
    }
    elseif ($scanNote) {
        Write-Warning $scanNote
    }

    Write-Host ("Готово. Удалено сессий: {0}." -f $removed.Count)
}
finally {
    # Возвращаем контейнер в исходное состояние даже если выше была ошибка.
    # В -WhatIf сюда не заходим вовсе: контейнер не трогали.
    if ($manageContainer) {
        # Контейнер поднимали только ради скана, а дальше работа прервалась (например,
        # отказ от удаления без субагентов): вернуть его в остановленное состояние.
        if ($weStartedContainer -and -not $stoppedByUs) {
            if ($PSCmdlet.ShouldProcess($ContainerName, ("остановить контейнер, поднятый только для скана: {0} stop {1}" -f $DockerExe, $ContainerName))) {
                $stop = Invoke-Docker -Arguments @('stop', '-t', "$StopTimeoutSeconds", $ContainerName) -AllowFailure
                if ($stop.ExitCode -eq 0) {
                    $stoppedByUs = $true
                    $containerUp = $false
                }
                else {
                    Write-Warning ("не удалось остановить контейнер: {0}. Остановите вручную: {1} stop {2}" -f $stop.Output, $DockerExe, $ContainerName)
                }
            }
        }

        if ($KeepStopped) {
            if ($stoppedByUs) { Write-Host 'Контейнер оставлен остановленным (-KeepStopped).' }
            else { Write-Warning ("контейнер остался запущенным: остановите его вручную: {0} stop {1}" -f $DockerExe, $ContainerName) }
        }
        elseif ($containerWasRunning) {
            if (-not $stoppedByUs) {
                # Работа прервалась до остановки (например, отказ от удаления без
                # субагентов) - контейнер и не трогали.
                Write-Host 'Контейнер оставлен запущенным.'
            }
            elseif ($PSCmdlet.ShouldProcess($ContainerName, ("запустить контейнер: {0} start {1}" -f $DockerExe, $ContainerName))) {
                $start = Invoke-Docker -Arguments @('start', $ContainerName) -AllowFailure
                if ($start.ExitCode -ne 0) {
                    Write-Warning ("не удалось запустить контейнер: {0}. Запустите вручную: {1} start {2}" -f $start.Output, $DockerExe, $ContainerName)
                }
                else {
                    Write-Host 'Контейнер запущен.'
                }
            }
        }
        elseif ($weStartedContainer) {
            # Он был остановлен до запуска, мы поднимали его только ради скана - оставляем как было.
            if ($stoppedByUs) {
                Write-Host 'Контейнер оставлен остановленным (был остановлен до запуска).'
            }
            else {
                Write-Warning ("контейнер остался запущенным: остановите его вручную: {0} stop {1}" -f $DockerExe, $ContainerName)
            }
        }
    }
}
