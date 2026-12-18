# dsh-trash-plugins

Корзина для сессий DeepSeek Harness: два плагина DSH и хостовый скрипт очистки.

Каталог объединяет три части одного механизма:

| Компонент | Где работает | Роль |
|---|---|---|
| [dsh-trash](dsh-trash/README.md) | внутри DSH (Host-плагин) | Помечает сессии «в корзину» и убирает их из обычного списка, не удаляя |
| [dsh-trash-ui](dsh-trash-ui/README.md) | браузер (клиентский плагин) | Дорисовывает меню `/`: иконки у строк `Trash`/`Restore` и сразу развёрнутая карточка результата |
| `Clear-DshSessions.ps1` / `.sh` | хост, вне контейнера | Физически удаляет помеченные сессии, их субагентов и вложения; останавливает и возвращает контейнер |

Ключевая идея: **плагины ничего не удаляют**. `dsh-trash` — это обещание
удалить (запись в `<DSH_HOME>/trash.json`), `dsh-trash-ui` — удобство ввода, а
настоящее удаление выполняет хостовый `Clear-DshSessions.ps1` (Windows) или
`Clear-DshSessions.sh` (Linux/WSL), поэтому его и
нужно запускать там, где живёт Docker и смонтированный `DSH_HOME`.

## Как это работает вместе

1. **Пометка.** Пользователь пишет `/trash` (или `/trash <id>...`). Плагин
   `dsh-trash` без обращения к ИИ-модели — то есть без расхода токенов — пишет id
   чата в `<DSH_HOME>/trash.json` и возвращает результат.
2. **Архивация.** С небольшой задержкой (по умолчанию 2 с, чтобы ответ успели
   прочитать) плагин в фоне скрывает помеченные сессии из обычного списка через
   `archiveSession(id, { stopActivity: true })`. Архивация вспомогательная: ошибка
   архивации не отменяет запись в корзину.
3. **Визуальная часть.** `dsh-trash-ui` дорисовывает в меню `/` иконки на
   строках `trash`/`restore` и раскрывает карточку результата команды (штатная
   карточка стартует свёрнутой). Команды, аргументы и журналирование он не
   меняет.
4. **Проверка и отмена.** `/trash list` показывает содержимое корзины,
   `/restore <id>...` убирает id из корзины и возвращает сессию из архива.
5. **Очистка.** Когда пользователь готов к удалению, на хосте запускается
   `Clear-DshSessions.ps1`. Он останавливает контейнер с DSH (тот держит
   `session.lock` и перезаписывает `workspace.json` из памяти), удаляет каталоги
   сессий, проекционный кэш, вложения и чистит id из реестра, после чего
   возвращает контейнер в исходное состояние.

## Состав каталога

```text
dsh-trash-plugins/
├── README.md                  # этот файл
├── Clear-DshSessions.ps1      # очистка на хосте: Windows PowerShell 5.1+
├── Clear-DshSessions.sh       # очистка на хосте: Linux и WSL (bash, тот же набор параметров)
├── package.json               # мета-bundle: подключает оба плагина одной строкой
├── cordis.patch.yml           # его patch: вставляет строки trash и trash-ui
├── dsh-trash/                 # Host-плагин: /trash, /restore, CLI
│   ├── lib/                   # index.js, commands.js, store.js
│   ├── bin/dsh-trash.mjs      # CLI без плагина
│   ├── cordis.patch.yml
│   └── README.md
└── dsh-trash-ui/              # клиентский плагин: иконки и карточка
    ├── lib/                   # index.js, client.js
    ├── cordis.patch.yml
    └── README.md
```

Тесты: `dsh-trash/test`, `dsh-trash-ui/test` (node --test) и
`test/clear-sessions.test.sh` (bash-порт скрипта очистки с заглушкой docker).

## Установка

Оба плагина — обычные out-of-tree bundle, сборка не нужна (только Node.js ESM).

### Одной строкой: мета-bundle

В корне репозитория лежит пакет `dsh-trash-plugins` — конфигурационный bundle,
который вставляет обе строки сразу, поэтому ставить его достаточно одного раза:

```bash
dsh plugin --profile web add "github:an3soft/dsh-trash-plugins#DSH-0.3.0-rc.3"
```

Или, если репозиторий уже склонирован:

```bash
dsh plugin --profile web add /path/to/dsh-trash-plugins
```

Что внутри: корневой `package.json` с `dsh.bundle.patch` и `cordis.patch.yml`,
который вставляет строки `trash` и `trash-ui`. Зависимостей на подпакеты у
мета-пакета нет — по правилам диалекта загрузчика относительный `name`
привязывается к каталогу самого patch-файла, поэтому `./dsh-trash/lib/index.js` и
`./dsh-trash-ui/lib/index.js` указывают внутрь этого же пакета. Поле `files` в
корневом `package.json` удерживает нужные файлы (включая уже собранный
`dsh-trash-ui/lib/client.js`) при установке из git: сборка не требуется.

### По отдельности

Если нужен только один плагин — ставьте его подкаталог, а не корень:

```bash
dsh plugin --profile web add "github:an3soft/dsh-trash-plugins#DSH-0.3.0-rc.3&path:/dsh-trash"
dsh plugin --profile web add "github:an3soft/dsh-trash-plugins#DSH-0.3.0-rc.3&path:/dsh-trash-ui"
```

Локальные копии (как в контейнере разработки):

```bash
dsh plugin --profile web add link:/home/node/dsh-trash
dsh plugin --profile web add link:/home/node/dsh-trash-ui
# включить оба bundle: Settings → Plugins, либо RPC pluginManager/setBundleEnabled
```

Не ставьте мета-bundle и отдельные плагины одновременно: строки `trash` и
`trash-ui` продублируются и композиция не соберётся.

`dsh-trash-ui` — dual-face пакет: пустая Host-половина нужна лишь для того, чтобы
загрузчик увидел `dsh.client` и собрал браузерный бандл. После установки обновите
страницу, если меню или карточки уже были отрисованы.

## Команды

| Команда | Действие |
|---|---|
| `/trash` | Пометить текущий чат и в фоне архивировать его |
| `/trash <id>...` | Пометить указанные сессии |
| `/trash list` | Показать корзину |
| `/restore` | Убрать текущий чат из корзины (без разархивации) |
| `/restore <id>...` | Убрать id из корзины и вернуть сессии из архива |
| `/restore all` | Очистить корзину и разархивировать всё |

Файл `trash.json` — массив объектов `{ "sessionId": "...", "addedAt": "..." }`;
совместим с навыком `trash-session` и хостовым скриптом. Команды доступны в
интерактивных UI (Web, TUI); в headless/ACP используйте CLI:

```bash
node /home/node/dsh-trash/bin/dsh-trash.mjs add session-123
node /home/node/dsh-trash/bin/dsh-trash.mjs list
node /home/node/dsh-trash/bin/dsh-trash.mjs restore all
```

## Финальная очистка: Clear-DshSessions.ps1 / Clear-DshSessions.sh

Скрипт рассчитан на связку с контейнером — например
[dsh-container](https://github.com/an3soft/dsh-container), где DSH работает в
Docker, а `DSH_HOME` смонтирован с хоста (`-v "<хост>/.dsh:/home/node/.dsh"`).
Именно поэтому `trash.json` и каталоги сессий видны скрипту напрямую, а
`-ContainerName` обязателен: без остановки контейнера правки реестра потерялись
бы, а состав субагентов невозможно узнать без скана логов внутри контейнера.

Есть две реализации с **одинаковым набором параметров, значениями по умолчанию,
порядком шагов и текстом сообщений**:

- [Clear-DshSessions.ps1](Clear-DshSessions.ps1) — Windows PowerShell 5.1+;
- [Clear-DshSessions.sh](Clear-DshSessions.sh) — Linux и WSL (bash 4+).

```powershell
# посмотреть план, ничего не меняя (docker не вызывается вообще)
.\Clear-DshSessions.ps1 -DshHome 'F:\DSH\.dsh' -ContainerName dsh-container -WhatIf

# удалить всё, что помечено «в корзину», вместе с субагентами
.\Clear-DshSessions.ps1 -DshHome 'F:\DSH\.dsh' -ContainerName dsh-container

# дополнительно вычистить объекты вложений, на которые никто не ссылается
.\Clear-DshSessions.ps1 -DshHome 'F:\DSH\.dsh' -ContainerName dsh-container -PruneOrphans
```

То же самое в Linux/WSL — те же имена и значения, регистр не важен
(`-dshhome`, `-withsubagents false`, `-FromTrash:$false`):

```bash
chmod +x Clear-DshSessions.sh

./Clear-DshSessions.sh -DshHome /home/node/.dsh -ContainerName dsh-container -WhatIf
./Clear-DshSessions.sh -DshHome /home/node/.dsh -ContainerName dsh-container
./Clear-DshSessions.sh -DshHome /home/node/.dsh -ContainerName dsh-container -PruneOrphans
./Clear-DshSessions.sh -SessionId session-9963ddc2-8b15-4bd6-b8e1-5dffb6c8de38 -KeepStopped
```

Отличия только в синтаксисе ключей: PowerShell берёт `-Name value` и
`-Name:$false`, bash-версия понимает ещё `-Name=value`, `--name value` и
`-Name:value`. Пустой `-ContainerName=` (или `-ContainerName ''`) означает «dsh
уже остановлен вручную» — как и в PowerShell.

Что делает скрипт:

1. сканирует логи сессий внутри контейнера (ссылки на вложения и субагенты);
2. останавливает контейнер и убеждается, что он остановлен;
3. удаляет каталог каждой сессии `sessions/<bucket>/<session-id>`, её проекционный
   кэш и, по умолчанию, субагентов транзитивно;
4. вычищает id из `global.archivedSessionIds`, `global.pinnedSessionIds` и
   `sessionIds` воркспейсов, сделав копию `workspace.json.bak-<метка времени>`;
5. удаляет вложения, на которые не ссылается ни одна оставшаяся сессия;
6. возвращает контейнер в исходное состояние — в том числе при ошибке на шагах
   2–6 (был запущен — запустит снова, был остановлен — оставит остановленным).

Основные ключи:

| Ключ | Смысл |
|---|---|
| `-DshHome` | Каталог `DSH_HOME` с `profiles/`, `sessions/`, `storages/`, `trash.json` |
| `-ContainerName` | Имя или id контейнера с DSH; нужен для скана логов и остановки |
| `-FromTrash` | Чистить корзину; **включён по умолчанию** |
| `-AllArchived` | Чистить весь архив вместо корзины (прежнее поведение) |
| `-SessionId` | Явный список id, независимо от корзины и архива |
| `-WithSubagents` | Удалять субагентов вместе с родителем; **включён по умолчанию** |
| `-PruneOrphans` | Удалять объекты вложений без ссылок (осторожно: потеряется неотправленный черновик) |
| `-PruneOrphanAgents` | Удалять зависших субагентов, чей родитель уже удалён |
| `-KeepStopped` | Не поднимать контейнер обратно |
| `-KeepBackups` | Сколько копий `workspace.json.bak-*` оставлять (по умолчанию 2) |

Без `-AllArchived` или `-SessionId` удаляется **только корзина** — остальной
архив не трогается. Если хотя бы один каталог удалить не удалось,
`workspace.json` не изменяется. Полное описание параметров, режимов и логики
вложений — в комментарии `.DESCRIPTION` в начале
[Clear-DshSessions.ps1](Clear-DshSessions.ps1) и в `-Help` у
[Clear-DshSessions.sh](Clear-DshSessions.sh).

### Зависимости Linux-версии

bash-скрипту нужны `bash` 4+ (ассоциативные массивы), `find`, `awk`, `sed` и
`docker` — всё это есть в любом дистрибутиве WSL по умолчанию. Для правки
`workspace.json` используется `python3`, а если его нет — `node`; принудительно
выбрать бэкенд можно переменной `DSH_CLEAR_JSON_BACKEND=node`. Сам скан логов,
как и в PowerShell-версии, выполняется `node` внутри контейнера, потому что
распаковывать zstd на хосте нечем.

## Требования


- Node.js `^24.22.3 || >=26.13.1` — ровно то, что требует `@deepseek-ai/dsh`
  0.3.0-rc.3 (оба плагина объявляют это же в `engines.node`), и DSH с поддержкой
  bundle-плагинов;
- Docker и запущенный контейнер с DSH (для очистки); подойдёт
  [dsh-container](https://github.com/an3soft/dsh-container);
- Windows PowerShell 5.1 или PowerShell 7+ на хосте — файл сохранён в UTF-8 с
  BOM, при правке BOM нужно сохранять, иначе кириллица станет нечитаемой и скрипт
  не разберётся.

## Совместимость

Проверено на **DSH 0.3.0-rc.3** (`latest` на npm) и **0.2.2-rc.5**. Проверка
делалась по исходникам релиза и на живом экземпляре 0.3.0-rc.3, поднятом в
изолированном `DSH_HOME` с обоими плагинами из этого репозитория.

| Поверхность | Состояние |
|---|---|
| `ctx.commands.register` (имя, `description`, `input.hint`, `handler`, `invocation.rawInput`, `invocation.agent.session.id`) | без изменений |
| `workspaceRegistry.archiveSession(id, { stopActivity: true })` / `unarchiveSession(id)` | без изменений |
| Слот `conversation.chat.commandview` | тот же (`keyed`, `scope: session`); карточка результата работает |
| `DisclosureRow` из `@deepseek-ai/dsh-client-ui-primitives` и иконки `IconTrashOutlineRegular` / `IconUnarchiveOutlineRegular` | экспортируются, все используемые пропсы на месте |
| Регистрация клиентского бандла `window.__ModuleLoader__.load({ id, factory })` | без изменений |
| Манифест `dsh.client` (`platform`, `immediately`, `inject`) | принимается; строка `dsh-trash-ui` попадает в boot-граф и отдаётся как `plugins/??dsh-trash-ui/client.js` |

**Иконки в меню.** Штатного поля иконки у сторонних Host-команд в 0.3.0-rc.3
по-прежнему нет: `CommandDescriptor` не содержит `icon`, карта `HOST_FACES` в
`dsh-client-ui-commands` осталась приватной и ключуется первыми сторонами, а
клиентская `CommandContribution` хотя и получила поле `icon`, но не может
совпасть по имени с Host-командой — клиент бросает ошибку коллизии. Поэтому
`dsh-trash-ui` остаётся нужным, а декорация уже отрисованного меню — единственным
способом. Разметка при этом не изменилась: строка меню — это
`button[role="option"]` с `span` имени, куда декоратор и вставляет SVG.

**Формат сессий и данные.** `SESSION_FORMAT_VERSION` в обеих версиях равен 4, то
есть версия формата не менялась и старые логи читаются без миграции. Имена файлов
те же (`session.jsonl` / `session.v<N>.jsonl` / `*.jsonl.zstd`), путь проекционного
кэша тот же (`storages/session_projcache/sessions/<id>.json`), хранилище вложений
то же (`attachments/v1/objects`). Запущенный 0.3.0-rc.3 создаёт
`storages/workspace.json` с той же структурой, что и 0.2.2-rc.5: домен
`{"unit":{"name":"workspace","version":2}}` и
`global: { archivedSessionIds, pinnedSessionIds, workspaceIds }` — именно их правит
`Clear-DshSessions.ps1` и его bash-порт. Отдельного сохраняемого индекса сессий у JSONL-провайдера
нет, каталог перестраивается сканированием, поэтому ручное удаление каталогов
сессий остаётся корректным.

**Важно про SQLite-стор.** Всё вышесказанное относится к штатному провайдеру
`@deepseek-ai/dsh-session-persistence-jsonl`. Если профиль заменил его на
опциональный `@deepseek-ai/dsh-session-persistence-sqlite`, логи лежат в
`<DSH_HOME>/.segments/sessions.sqlite`, и оба скрипта очистки для такого
профиля неприменим: он не найдёт субагентов и ссылки на вложения, а удаление
каталогов сессий не вычистит базу.

## Ограничения

- `/trash list` показывает id и время, но не заголовки чатов: у Host-команды
  текстовый результат без доступа к проекциям заголовков.
- Иконки в меню — обход отсутствующего поля `icon` у сторонних Host-команд: это
  декоратор уже отрисованного меню, зависящий от разметки
  `button[role="option"]` (проверено на 0.2.2-rc.5 и 0.3.0-rc.3). При крупном
  редизайне меню пакет можно просто убрать — команды продолжат работать.
- Параллельная запись плагина и хостового скрипта не сериализуется
  межпроцессным локом; на практике они не пересекаются по времени.

## Тесты

```bash
cd dsh-trash    && node --test test/*.test.mjs
cd dsh-trash-ui && node --test test/*.test.mjs
bash test/clear-sessions.test.sh          # bash-порт скрипта очистки
```

Тест скрипта очистки подменяет `docker` заглушкой (inspect/start/stop/ps/exec), а
скан логов выполняет настоящий `node` по фикстуре `DSH_HOME`: проверяются корзина,
архив, `-SessionId`, субагенты и ничьи агенты, вложения и `-PruneOrphans`,
`-WhatIf`, `-KeepStopped`, `-KeepBackups` и оба JSON-бэкенда.

## Лицензия

MIT.
