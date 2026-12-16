# Per-folder indexing rules: top-level-only and kind filters

**Дата:** 2026-11-04 (ревизия 5 — 2026-12-16, актуально для `0.1.32`).
**Статус:** фазы 1–3 сделаны; фаза 4 отложена. Предшественники: `docs/roadmap-plan.md` (контекст),
`docs/file-operations-plan.md` (образец стиля).

**Что изменилось в ревизии 5 (0.1.32, дерево подпапок и приоритет):**
- Явная галочка или собственное правило папки теперь имеют безусловный приоритет над настройками и правилами
  предков. Без собственной настройки папка наследует ближайшего предка; `shallow` (`Read subfolders by default` выкл.)
  исключает детей по умолчанию, но явно выбранная ветка (свой выбор или правило) читается целиком.
- Собственное правило хранится с флагом `RootRule.explicit` (Swift `RootRule.explicit`, Rust
  `settings::RootRule.explicit` в `root_rules`), поэтому правило со всеми дефолтными значениями не удаляется как
  «пустое» и может открыть ветку под ограничивающим родителем. `set_root_rule` принимает `remove: true` для явного
  удаления; `clean_rule` по-прежнему нормализует неявные старые правила. `rules_to_arguments` передаёт явные
  дефолтные правила в `--root-rule`.
- Явно выбранная подпапка под исключённым/`shallow` родителем хранится как вложенный корень в `settings.folders`;
  `Shell::folders()` (`effective_folders`) добавляет папки с `root_rules`, если только они не исключены точным
  `skipped`; `Crawler` ищет правило по ближайшему `root_rules` (выбранные корни больше не являются границей правила),
  `shallowStops` не останавливает ветку, начатую вложенным выбранным корнем; `IndexStore.scopeRanges` вычитает
  пропуски из каждого корня отдельно, поэтому вложенный выбранный корень не вырезается пропуском родителя.
- UI: в Settings → Folders → Rules и Setup раздел **Subfolders** идёт первым и содержит общее ленивое дерево
  (`subfolderTree` в `shell/ui/rules.js`): загрузка детей при раскрытии (`list_subfolders` — async `spawn_blocking`,
  скрытые и symlink-папки пропускаются), порция 25 строк с «Show more», фильтр по имени при >8 детях, ограниченная
  высота, состояния загрузки/ошибки с «Try again», сохранение раскрытых узлов/фильтра. У строки видны наследованное
  состояние, бейджи `own rule` / `excluded here` / `chosen here`, `use parent` и `Rules…`.
- Редактор подпапки открывается со значениями **унаследованного** правила (а не дефолтами); кнопка удаления —
  `Use parent's rule` / `Use default settings`; `Scan its subfolders` переименован в `Read subfolders by default`.
- `set_skipped` принимает необязательный `folders` (валидирует сохранение верхних корней), возвращает обновлённые
  `folders`/`storedFolders`; `remove_folder` удаляет и вложенные явные корни. Тесты: Swift
  `aRuleFolderUnderATopLevelOnlyAncestorReadsItsBranch`, `aDefaultOwnRuleReopensASubfolder`,
  `aChosenRootInsideASkippedFolderIsNotCutOutOfTheScope`; Rust `an_own_rule_folder_inside_skipped_or_shallow_is_a_search_root_but_an_exact_skip_wins`,
  `an_explicit_default_rule_is_kept_and_sent_as_a_rule_of_its_own`; живой CDP `tree-priority-live.mjs`,
  `setup-tree-live.mjs`; итог 377 Swift (1 известный symlink), 129 Rust.

**Что изменилось в ревизии 4:** добавлены разделы «Фаза 2» и «Фаза 3» с итоговой реализацией — z-гейт едет в запросе
`folders` (и повторяется на `ready` нового helper'а), профиль слоёв живёт в `window.js`, а вместо карты `typeRules`
сделан `tagTypes` (skip уже есть в skip types, full — отсутствие записи), с метой `tag_types` и точечной
постановкой записей в очередь. Числа прогонов — 152 Swift-теста (151 прошли) и 66 cargo. Дальше — раздел «После
0.1.6»: аудио на папку двумя битами, видимость тегов, оценка с правилами (0.1.7), и «После 0.1.7»: Rescan и Re-read
одной папки (0.1.8).

**Что изменилось в ревизии 3:** добавлен дефект Д8 (`status.rs` терял `left_out` на первом проходе — причина не
доходила до Settings), в 1.1 записан `kindSkips` (счёт файла, который обходят два выбранных корня), в 1.2 —
что `--root-rule` требует полный объект (`root` и `shallow`), в конце — раздел «Внедрено и проверено» с числами и
командами проверки.

**Что изменилось в ревизии 2** (подробности — в «Найденные дефекты прежнего плана»): правило привязывается к
ближайшему *выбранному* корню для каждого пути, а не к входному корню обхода; `kinds` не применяются к
code-индексу; `leftOut` привязывается к выбранному корню, иначе Settings не покажет причину; правила едут только в
`index-service` и `estimate`, не в `search-service`; `estimate` сегодня игнорирует исключения — это баг, чинится в
фазе 1; watcher перестаёт рекурсивно следить за shallow-корнями; UI получает правила из `settings_info`, а удаление
папки чистит её правило. В фазах 2–3 исправлена проводка (пороги живут в `window.js`; теги — не `LIKE '%.mp3'`).

## Цель

Два пер-корневых правила индексации, живущих рядом в Settings → Folders:

1. **Типы на папку** — «в этой папке только изображения, в той только видео».
2. **Только верхний уровень** — «не ходить вглубь этой папки».

Почему в одном документе: оба — пер-корневые правила обхода, едут через одну проводку (Settings → шелл → аргументы
helper'а → Crawler), один тестовый набор и один релиз. Поиск отдельно не настраивается — он ищет по индексу;
правило применяется в краулере, и выдача следует за индексом (см. «Отвергнутые решения»).

## Проверено по коду (2026-11-04)

Ниже — состояние кода **до** правок ревизии 3 (номера строк оттуда же); что стало после — в 1.1 и 1.8.

- `Crawler.crawl` (`Crawler.swift:46`) обходит входные корни по одному (`:68`), а **выбранные** корни держит отдельно
  (`chosen`, `:61`) и передаёт их из синка (`Indexer.swift:127`). Контекст входа — ближайший выбранный предок
  (`:71-72`), а не сам вход. Входы и выбранные корни — не одно и то же: при частичном синке входы — это изменённые
  папки (`Indexer.swift:101-126`), при вложенных выбранных корнях — ещё и они.
- `foundRoot[url.path] = root.path` (`Crawler.swift:169-170`) запоминает **входной** корень и отбрасывает повторные
  находки; при обходе внешнего корня файл вложенного выбранного корня получает владельца-внешний корень.
  `leftOut` внутри `visit` тоже пишется под `root.path` (`:125, :136, :143-165, :205, :221`), а Settings ищет
  причину по пути **выбранной** папки (`shell/ui/settings.js:220`).
- `DirectoryWalk.skipDescendants()` (`Platform/Portable/Files+Portable.swift:196`: `opened = nil`) — готовая точка
  остановки: после обработки каталога ход не входит в него. У macOS-ветки (`FileManager.enumerator`) та же
  семантика.
- `Rules.classify` возвращает `.index(kind)` / `.skip(reason)` / `.ignore` (`Rules.swift:3-7`); `kind` известен до
  `FileSystem.info` (`Crawler.swift:139-147`) — стат обречённого файла не нужен.
- Синк сам удаляет выпавшие строки (`Indexer.swift:169-173`), поэтому смена правила — **resync, не reindex**.
  `fingerprint` (`Model.swift:80-85`) — явный список бюджетов, правило туда не попадает.
- `IndexService` при старте всегда делает полный синк (`syncRequested = true`), а оболочка перезапускает helper,
  если аргументы изменились (`shell/src-tauri/src/helper.rs:255, :316`). Значит `save → apply_folders → run_index`
  сам сходится к новому правилу в любую сторону (и сужение, и снятие правила).
- Code-индекс получает `args.options` и включает `code = true` (`Sources/digup/main.swift:482-483`): правила,
  попавшие в общие `IndexOptions`, применились бы и к нему.
- `folder_arguments()` (`main.rs:326`) едет и в `index_launch` (`:268`), и в `search_launch` (`:229`), и в
  стартовый `search-service` (`:934`); `estimate` (`:451-461`) собирает аргументы сам и **не** передаёт ни
  `--exclude`, ни `--exclude-ext`, ни `include_datasets`-независимые правила.
- `estimate` идёт через тот же `Crawler.crawl` (`Sources/digup/main.swift:279`) — правила и исключения,
  доехавшие до `estimate`, дают сходный с фактом прогноз.
- Watcher следит рекурсивно (`watcher.rs:57`) и фильтрует события по `Rules.isWalked`-подобному `walked`
  (`:96-110`); типы фильтруются одним глобальным списком (`:29, :43-44`).
- UI: строки папок рисует `folderRow()` (`settings.js:208`), причины — `reasonLines()` (`:189`), образец
  «поменял settings → save → apply_folders» — `set_skipped` (`main.rs:2537`), вопросы «в строке» —
  `confirmRemoval()` (`settings.js:259`) поверх `.confirm` (`settings.css:52-55`).
- `FolderSelection.folders` (`FolderSelection.swift:47`) выбрасывает вложенный выбранный корень, если внешний
  ищется целиком; это macOS-эталон, оболочка передаёт `settings.folders` как есть, а `Crawler` берёт `chosen`
  напрямую. Вложенные корни в форке живут (setup кладёт и родителя, и выбранную подпапку).

## Найденные дефекты прежнего плана

### Д1. Правило цеплялось к входному корню обхода, а не к владельцу файла

Прежний текст: «правило текущего корня» + `chosen.filter(...).max(by: count)` на входе, shallow — сравнением
`url.path == rootPath`. Это верно только когда входы совпадают с выбранными корнями. В форке это не так:

- частичный синк обходит изменённые папки (`Indexer.swift:101-126`), и `root.path` — подпапка, а не корень;
- при вложенных выбранных корнях внешний обход первым доходит до файлов внутреннего (`foundRoot` отбрасывает
  повторные находки, `Crawler.swift:169`), и файл получил бы правило внешнего корня;
- shallow-проверка «папка == входной корень» во время частичного синка не пускала бы вообще ничего (вход — не
  корень), а во время полного — пускала бы подпапки вложенного корня, если внешний корень shallow.

**Решение:** владелец пути = ближайший **выбранный** корень (`chosen`), кэш по каталогам:

```swift
var owners: [String: String] = [:]          // каталог → владелец ("" = нет)
func owner(of path: String) -> String? {
    let found: String
    if let known = owners[path] { found = known } else {
        found = chosen.filter { $0 == path || FolderSelection.isInside(path, $0) }
            .max(by: { $0.count < $1.count }) ?? ""
        owners[path] = found
    }
    return found.isEmpty ? nil : found
}
```

Сравнение — через `FolderSelection.isInside` (на Windows без регистра), как везде в краулере. Кэш заполняется на
каталог, а не на файл (файл спрашивает владельца своего каталога): `O(выбранных корней)` на новый каталог, не на
файл.

### Д2. `kinds` протёк бы в code-индекс

`codeOptions = args.options` + `code = true` (`main.swift:482-483`). Правило «только изображения» на папке
опустошило бы code-индекс целиком. **Решение:** правила применяются только при `!options.code` (это уже ветка
классификации, `Crawler.swift:139`). UI правил — только у обычных папок.

### Д3. `leftOut` попадал не в ту папку

Причины писались под входным корнем. При частичном синке это подпапка, которой в Settings нет, — строка «not read»
не появлялась. **Решение:** `leftOut` и `foundRoot` пишут владельца (`owner(of:) ?? root.path`). Для случая
«вход = выбранный корень» поведение не меняется.

### Д4. Правила в `search-service` — лишний риск

`folder_arguments` — общая для индекса и поиска. Кривое правило сломало бы и поиск, который ничего не краулит.
**Решение:** отдельная `rule_arguments(settings)` только для `index_launch` и `estimate`.

### Д5. `estimate` уже сейчас врёт (не только про правила)

`estimate` (`main.rs:451-461`) не передаёт `--exclude`, `--exclude-ext` и `--include-datasets`; прогноз в setup
расходится с фактом, если человек что-то исключил. Это баг, найденный при проверке плана, и он мешает критерию
«estimate сходится с фактом». **Решение:** `estimate` получает `--exclude`/`--exclude-ext` из settings и
`--root-rule` для присланных папок; `--include-datasets` уже передаётся.

### Д6. Watcher остался бы рекурсивным

Shallow-корень с глубоким деревом (сборочный каталог, архив) слал бы синк на каждое изменение в глубине, который
краулер тут же отбрасывает. **Решение:** `FolderWatcher::start` получает список shallow-корней и следит за ними
`RecursiveMode::NonRecursive`; вложенные выбранные корни и так в `folders` и получают свой рекурсивный watch.
Типы: событие файла, который правило папки не индексирует, всё равно попросит синк — осознанный shortcut (фильтр
потребовал бы дублировать таблицы расширений движка в Rust); цена ограничена одной папкой, а не всем индексом.

### Д7. UI и уборка правил

Прежний план писал «профиль в settings.js читает `info.profile` из `main.rs:1216`» — такой строки нет, пороги
живут в `window.js:14-17`. Для фазы 1: правила обязаны приехать в `settings_info`, кнопка — в `folderRow`,
редактор — в строке (как `confirmRemoval`), а `remove_folder` обязан удалить правило папки. Заодно `remove_folder`
(`main.rs:2409`) чистит `skipped` через `Path::starts_with` — на Windows это сравнение с регистром, поэтому
`c:\one\photos\sub` переживает удаление `C:\One\Photos`. **Решение:** общий `inside(path, folder)` без регистра и
уборка `root_rules` в `remove_folder` и `apply_setup_folders`.

### Д8. `left_out` терялся, когда синк ставил в очередь новые файлы

`Status::apply` (`status.rs:58-66`) разбирал событие `sync` ветками `match`: `"sync" if count("new") > 0` стояла
**до** ветки, записывающей `left_out`, поэтому на первом проходе (новых файлов всегда > 0) причины не доходили до
Settings, и строка «N not read» появлялась только после второго синка. Нашлось при живой проверке: helper присылал
`left_out`, а страница показывала `null`. **Решение:** `"sync"` — одна ветка: сначала `left_out` (если объект),
потом `Indexing`/`Idle`; поведение счётчиков не изменилось. Тест `a_sync_that_queues_files_still_records_what_it_left_out`.

## Отвергнутые решения (чтобы не переобсуждать)

- **Раздельные правила для индексации и поиска** — нет: поиск ищет по индексу; «фильтр поверх индексированных»
  делает числа на чипах зависимыми от невидимого фильтра (тот класс UX-обмана, который мы сняли с All-files).
- **Fingerprint при смене правил** — нет: правило не меняет векторы; reindex уничтожил бы индекс без причины.
  Resync сам сходится к новому правилу.
- **Отдельный crawl-проход на корень с пост-фильтрацией** — нет: обход по одному корню уже есть; пост-фильтр дал бы
  неверные `leftOut`-репорты («not read» вместо «of a kind this folder doesn't index»).
- **Правило на каждую подпапку (дерево правил)** — нет: правило живёт только на выбранных корнях; вложенный корень
  получает своё правило, потому что он сам выбран.
- **Плагины с пользовательским кодом** (фаза 4) — отложено: песочница, ABI, privacy-контракт; декларативные
  правила закрывают 90% спроса.

## Фаза 1 — kind-фильтры и top-level-only на корень (ядро)

**Решение.** Новая секция settings (camelCase, как весь файл):

```json
"rootRules": {
  "D:/Photos":  { "kinds": ["image", "screenshot"], "shallow": false },
  "D:/Records": { "kinds": ["audio"],               "shallow": true  }
}
```

- Нет записи, `kinds` пуст, `shallow: false` — папка индексируется как сейчас.
- `kinds` — точные виды `FileKind`: `screenshot`, `image`, `pdf`, `doc`, `audio`, `video`. В UI «Pictures»
  отправляет и `image`, и `screenshot` (иначе скриншоты выпадут из «только изображения»).
- Данные — на Settings, НЕ в `IndexOptions.fingerprint`.

### 1.1 Engine: правило на владельца пути

- `Sources/DigUpKit/Model.swift`: `RootRule { root: String; kinds: Set<FileKind>?; shallow: Bool }`
  (`Codable`, `Sendable`, `Equatable`) и `IndexOptions.rootRules: [RootRule] = []`.
- `Crawler.crawl`: собрать `rules: [String: RootRule]` (ключ — `FolderSelection.crawlPath(rule.root)`), **только
  если `!options.code`**; `owner(of:)` из Д1.
- `kinds`: в `case .index(let kind)` (`Crawler.swift:183`), до `FileSystem.info`:
  `let kinds = rule.kinds.flatMap { $0.isEmpty ? nil : $0 }`; если `kinds` заданы и `!kinds.contains(kind)` →
  `leftOut("of a kind this folder doesn't index", under: owner)` и `return`. Счёт — через `kindSkips: Set<String>`:
  файл вложенного выбранного корня обходят оба корня (внешний и внутренний), а причина должна быть одна (иначе в
  Settings «2 of a kind…» на один файл).
- `shallow`: проверяется **до** ветки каталогов, по папке-контейнеру записи
  (`isDirectory ? url.path : deletingLastPathComponent`): если владелец этой папки — shallow-корень и папка не сам
  корень, то `walker.skipDescendants()`, причина `beyond the top level` (+ `folders beyond the top level` в
  `skippedFolders` и `leftOut` для самой подпапки) и `return`. Так частичный синк, обходящий папку внутри shallow-
  корня, не читает ничего — правило не обходится через изменённую подпапку. Файлы верхнего уровня владельца
  обрабатываются как обычно; вложенный выбранный корень не режется, потому что его владелец — он сам.
- `foundRoot` и все `leftOut(under:)` в `visit` — владелец (`?? root.path`).
- Пост-проходы (code project, datasets) уже берут `foundRoot` — получают исправленную привязку бесплатно.
- Стоимость: один фильтр по `chosen` на новый каталог (кэш), ноль изменений для папок без правил.

### 1.2 CLI: разбор аргументов

- `--root-rule <json>` в `Arguments.repeated` (`main.swift:73`), декодирование в `init` (он уже `throws`):
  `{"root":"D:/Photos","kinds":["image"],"shallow":true}` → `[RootRule]`. Нечитаемый JSON или неизвестный вид —
  `CLIError` (шелл присылает только провалидированный JSON; ошибка означает баг, и молча индексировать «всё»
  нельзя). Объект обязан содержать `root` и `shallow` — синтезированный `Decodable` не подставляет значения по
  умолчанию; шелл всегда шлёт оба ключа, а ручной объект без `shallow` отвергается с внятной ошибкой (проверено).
- `options.rootRules = rootRules` рядом с `--include-datasets` (`main.swift:109-118`).

### 1.3 Shell: settings → helper

- `settings.rs`: `root_rules: BTreeMap<String, RootRule>` + `RootRule { kinds: Vec<String>, shallow: bool }`
  (оба с `#[serde(default)]`). `kinds` — строки, а не enum: неизвестное имя из будущей/правленой версии не должно
  ронять загрузку settings (иначе весь файл уедет в `.bad` и настройки обнулятся).
- `main.rs`: `const KINDS: [&str; 7]`; `rule_arguments(&Settings)` рендерит `--root-rule` только для непустых
  правил и выбрасывает неизвестные виды; пустой `kinds` в JSON не пишется (отсутствие = все виды).
- `index_launch` (`main.rs:268`) и `estimate` — `args.extend(rule_arguments(&settings))`; `search_launch` — нет.
- `estimate` дополнительно получает `--exclude` и `--exclude-ext` из settings (Д5).
- `set_root_rule(folder, kinds, shallow)` по образцу `set_skipped`: путь сверяется с `settings.folders` через
  `models::same_path`; ключ — написание из `settings.folders`; пустое правило удаляет запись; save → `apply_folders`.
- `remove_folder` и `apply_setup_folders` чистят `root_rules` (Д7), `remove_folder` — ещё и `skipped` без регистра.
- `settings_info`: `"rootRules": settings.root_rules`.

### 1.4 UI: Settings → Folders

- `folderRow()` (не code): в `side` перед Remove — кнопка «Rules», открывает редактор строкой ниже (как
  `confirmRemoval`): чекбоксы Pictures / PDFs / Documents / Recordings / Videos, переключатель «Scan its
  subfolders» (снят = только верхний уровень, `shallow`), Save и Cancel. Всё отмечено = правила нет (пусто);
  «Pictures» = `image` + `screenshot`.
- **Тот же редактор — на экране добавления папок** (`setup.js`, «Add Folders…» → окно «What should DigUp Plus
  search?»): у выбранной строки ссылка «Rules», итог — строкой под папкой («pictures only · top level only»), а
  `apply_setup_folders(folders, skipped, rules)` сохраняет правила **до** `apply_folders`, поэтому первый проход уже
  их соблюдает. Иначе папку сначала просканировали бы целиком, а правило поставили бы потом. `rules_for()` (main.rs)
  сверяет ключи с добавляемыми папками через `same_path` и выбрасывает пустые/неизвестные правила; `clean_rule()`
  общий с `set_root_rule`. Для папок кода (`?code`) контрол скрыт; правило получает строка, которая сама является
  выбранным корнем (у вложенного выбранного корня — позже, в Settings).
- **Глубина — один механизм, а не два:** на экране добавления «Scan subfolders» (вкл. по умолчанию) раскрывает
  список подпапок прямо в редакторе (чекбокс = читать), а снятый переключатель означает `shallow` и снимает
  выбранные подпапки-корни этой папки, чтобы не оставалось «и top level only, и подпапка внутри». Отдельная кнопка
  «…» со списком подпапок убрана — она дублировала то же место и прятала контрол.
- `reasonLines()` — две строки-перевода: «of a kind this folder doesn't index», «folders beyond the top level».
- Правило читается из `info.rootRules` поиском по `samePath` (пути могут отличаться регистром).

### 1.5 Watcher: shallow без рекурсии

- `FolderWatcher::start(..., shallow: &[PathBuf], ...)`: `RecursiveMode::NonRecursive` для shallow-корней,
  `Recursive` для остальных. Code-watcher передаёт пустой список.
- В шапке `watcher.rs` — строка про shortcut: событие неиндексируемого типа в папке с `kinds` всё равно просит
  синк; апгрейд — когда на больших библиотеках это станет заметно.

### 1.6 Тесты

Swift (новая сюита `RootRulesTests` рядом с `CrawlerTests`):

1. `kinds` режет вид и пишет причину в `leftOut` под выбранным корнем.
2. `shallow` индексирует файлы корня и не индексирует подпапки; причина «folders beyond the top level».
3. Пустое правило = байт-в-байт как без правил (регресс).
4. Вложенные корни: `A` kinds=[image], `A/B` kinds=[video] → `A/x.jpg` и `A/B/y.mp4` в индексе, `A/B/z.jpg` нет.
   Это тест на Д1 (обход `A` первым).
5. Частичный синк (`sync(roots, changedPaths:)`) с shallow-корнем: изменение верхнего файла индексируется,
   изменение в подпапке — нет.
6. Сходимость: индекс с правилом «все виды» → сузили до image → синк удаляет лишние строки, `summary.removed`
   совпадает; сняли правило → они вернулись (`summary.added`).

Rust (cargo):

7. `rule_arguments`: одно `--root-rule` на правило, пустое правило пропущено, неизвестный вид выброшен, JSON
   разбирается `serde_json`.
8. Round-trip settings с `rootRules` и загрузка файла без секции (старые настройки); неизвестный вид остаётся в
   файле (иначе настройки целиком уехали бы в `.bad`).
9. `inside()` (без регистра) — на удалении папки убирает и её саму, и вложенные пути.
10. `Status::apply`: `sync` с новыми файлами и `left_out` записывает и то, и другое (Д8).

### 1.7 Критерии приёмки

1. Папка A с kinds=["image","screenshot"]: видео внутри не индексируется, в leftOut видна причина, чипы не врут.
2. Папка B shallow: файлы верхнего уровня в индексе, подпапки — нет.
3. Снятие правила → resync возвращает полноту: пере-эмбеддинг только вернувшихся файлов.
4. Watcher: новый файл в A не того вида не появляется в выдаче; того вида — появляется; глубина shallow-корня не
   вызывает синков.
5. `estimate` с правилами сходится с фактом первой проходки (±10%) и учитывает `skipped`/`skipTypes`.
6. Правило не влияет на code-индекс.
7. `python .build/swift_test.py` — 147/148 (тот же symlink-сбой), `cargo test --locked` — 64 зелёных,
   `node --check shell/ui/*.js` — чисто, `digup eval evals/*.json` — настройки по умолчанию не менялись.

### 1.8 Внедрено и проверено (2026-11-04)

Изменённые файлы:

| Файл | Что |
|---|---|
| `Sources/DigUpKit/Model.swift` | `RootRule`, `IndexOptions.rootRules` |
| `Sources/DigUpKit/Crawler.swift` | `rules`, `owner(of:)`, `kindSkips`, shallow-проверка по контейнеру, `leftOut`/`foundRoot` по владельцу |
| `Sources/digup/main.swift` | `--root-rule` (разбор, `CLIError`), `options.rootRules`, usage |
| `shell/src-tauri/src/settings.rs` | `root_rules: BTreeMap<String, RootRule>`, тест round-trip |
| `shell/src-tauri/src/main.rs` | `KINDS`, `clean_rule`, `rules_for`, `rule_arguments`, `inside`, `index_launch`/`estimate`, `set_root_rule`, `apply_setup_folders` с правилами, уборка в `remove_folder`, `settings_info`, `settings`-watcher `shallow` |
| `shell/src-tauri/src/watcher.rs` | `shallow: &[PathBuf]`, `NonRecursive`, shortcut-комментарий |
| `shell/src-tauri/src/status.rs` | Д8: `left_out` на любом `sync` |
| `shell/ui/settings.js` | кнопка «Rules», редактор в строке, `ruleText`, переводы причин |
| `shell/ui/setup.{js,html,css}` | «Rules» на экране добавления папок (`rulePanel`, `rulesObject`), «Choose Another Folder…» |
| `shell/ui/settings.css` | `.confirm.rules`, `.confirm .choice` |
| `Tests/DigUpKitTests/RootRulesTests.swift` | 6 тестов (kinds, shallow, пустое правило, вложенные корни, частичный обход, сходимость) |

Проверки (все прошли):

- `python .build/swift_test.py` — 145 тестов, 144 прошли; единственный сбой — известный symlink-тест (Win32 1314).
- `cargo test --locked` — 62 теста, 0 сбоев; `cargo build --locked` — успешно.
- `node --check` по всем `shell/ui/*.js` — чисто.
- Живой прогон helper'а на дереве из 5 картинок + 1 видео (`digup estimate`): без правила 5+1; `--root-rule
  shallow` — 5 картинок, подпапок 0; `--root-rule kinds=[image,screenshot]` — 5 картинок и
  `left_out: 1 of a kind this folder doesn't index`; битый JSON — ошибка и код 1.
- UI через CDP на dev-сборке: кнопка «Rules» есть, редактор открывается (Pictures/PDFs/Documents/Recordings/Videos +
  «Top level only»), Save пишет `rootRules` в settings.json (ключ — написание из `settings.folders`), строка папки
  показывает «pictures, PDFs, documents, recordings only».
- Тот же прогон доиндексировал реальный индекс: `digup status` → 5 векторов, вид только `image` (видео отсечено
  правилом, сохранённым из UI), повторный запуск — `added 0`, `unchanged 5`, причина в `left_out`, и в Settings
  строка «5 of 5 indexed · 1 not read · why» → «1 of a kind this folder doesn't index».
- Добавление папки с правилом (CDP на dev-сборке): на экране «What should DigUp Plus search?» у выбранной строки
  есть «Rules», панель даёт те же шесть галочек, строка показывает «pictures only · top level only», а
  `apply_setup_folders` с `rules` записал `rootRules` и запустил синк: 5 картинок остались, 2 записи и видео ушли
  (`removed: 2`, `left_out`: 2 «of a kind…», 1 «folders beyond the top level») — первый проход уже по правилу.
- Повторное открытие окна добавления папок: `setup_info` отдаёт `rootRules`, строка показывает «pictures only · top
  level only», а Save без изменений правило сохраняет (до этого окно о нём не знало и стёрло бы его).
- Watcher и `search-service` — по коду и тестам: в аргументах `index-service`/`estimate` есть `--root-rule` (правило
  применилось в живом индексе: 5 картинок, видео в `left_out`), у процесса `search-service` флага нет (проверено по
  командной строке).

Что осталось непроверенным вживую (только тестами): NonRecursive-watcher на живой папке (события глубины),
поведение на code-индексе с включённым правилом (правила туда не едут по построению), удаление папки с правилом на
Windows без учёта регистра (есть тест `inside`). `digup eval evals/*.json` не гонялся: поиск не менялся, а папка без
правила проходит те же ветки, что раньше (тест `noRuleLeavesTheCrawlAsItWas` сравнивает `candidates`, `leftOut` и
`skippedFolders`).

## Фаза 2 — пороги поиска в Settings (сделана 2026-11-04)

Settings → **Search** (новая вкладка): «Meaning match threshold» (число, 2.0 по умолчанию, 0.5–5.0) и «Images: the
weaker matches» — Standard (0.648/0.600), More/Loose (0.60/0.55), Fewer/Strict (0.68/0.64).

- **Сохранение:** `settings.rs` — `zgate: Option<f64>` и `image_tiers: Option<String>` (`None` = дефолт движка и
  `"standard"`; `Settings::gate()` отдаёт 2.0). Именно `Option`, а не число с serde-дефолтом: `Settings::default()`
  (файла ещё нет — первый запуск) serde-дефолты не применяет, и `zgate` оказывался `0` — поиск вообще без гейта.
  Нашлось живой проверкой собранного exe (`settings_info` → `zgate: 0`); тест теперь проверяет и `Settings::default()`.
  `Settings::search_settings` приводит значение в диапазон 0.5–5.0 и отбрасывает неизвестный профиль.
- **Применение z-гейта (исправленная проводка):** окно и панель `zgate` **не** отправляют — иначе пришлось бы править
  два места и помнить о них. Гейт едет в существующем запросе `{"op":"folders",…,"zgate":n}` (новое поле), который
  `SearchService` запоминает (`private var zGate`) и применяет по умолчанию к каждому `search`; явный `zgate` в
  запросе по-прежнему главнее (окно/панель могут его переопределить). Запрос уходит при каждом изменении настроек и
  **на каждый `ready`** нового процесса (`search_event`), поэтому перезапуск helper'а (idle-exit, падение) не
  возвращает старый гейт.
- **Профиль слоёв** живёт в окне: `IMAGE_TIER_PROFILES` в `window.js`, `imageTiers()` читает профиль из `window_info`
  (`main.rs`), промежуток weak = visible − weak профиля (был жёсткий `TIER_GAP`), защита низкой шкалы
  (`TIER_MIN_VISIBLE`) не тронута. Панель слоёв не имеет; `--zgate` в CLI остаётся для диагностики.
- **Проверено:** CDP на dev-сборке — вкладка Search с дефолтами, Save пишет `zgate: 1.5`, `imageTiers: "strict"` в
  settings.json, окно после `window_info` считает `{visible: 0.68, weak: 0.64}` (было 0.648/0.600).
  `evals/*.json` не гонялся: на Standard числа прежние (те же константы), а профиль влияет только на раскладку слоёв
  Images в окне.

## Фаза 3 — записи по тегам (mp3 и соседи): сделана 2026-11-04, проще плана

Вместо карты `typeRules` — одно множество: **`tagTypes`** (расширения, которые читаются только по тегам). Причины:

- режим `skip` уже есть — это существующее поле «Skip these file types»; второй механизм для того же поведения был бы
  дублированием;
- режим `full` — это отсутствие записи; `full → tags → full` и так сходится через симметричную разницу множеств.

**Решение:**

```json
"tagTypes": ["mp3", "m4a"]
```

- CLI: `--tag-type EXT` (repeatable, запятые тоже), `IndexOptions.tagTypes: Set<String>` — только для `index` и
  `estimate`, не для search-service.
- Движок (`Indexer.prepare`): аудио с расширением из множества → `MediaInfo.tags(of:)` вместо `AudioExtractor`:
  один текстовый сегмент (`addSegment(kind: .chunk, text: "title — artist — album…")`, вектора нет → находится
  словами и именем файла, в meaning-выдаче не участвует) и `state: done`. Модель при этом не грузится вовсе
  (проверено: `digup index` на WAV без `DIGUP_MODELS` — 0.04 с на файл, 0 векторов).
- Теги: ffprobe `-show_entries format_tags -of json`, ключи title/artist/album_artist/album/genre/date/track/composer,
  без повторов (`Platform/Portable/Media+Portable.swift`). На Apple — заглушка `[]` с комментарием: настройки Mac не
  предлагают правило, и ничего тегов там не просит.
- **Смена правила:** мета индекса `tag_types` (отсортированный JSON) сравнивается в `Indexer.sync`; расширения из
  симметричной разницы → `store.requeueRecordings(of:)` (сканирует только строки `kind = 'audio'`, не весь индекс) →
  синк сам дочитывает их. `fingerprint` не тронут. Возврат к full убирает теги и перечитывает звук; правило `skip`
  по-прежнему удаляет строки самим синком.
- `estimate`: для `tagTypes` не спрашивает длительность и не считает секунды прослушивания (тест
  `theEstimateCountsNoListeningForARecordingReadByItsTags`).
- UI: Settings → Folders → «Recordings read by their tags» (текстовое поле, как у skip types); рядом с ним — пояснение,
  что такие записи ищутся по словам тегов, а не по звуку.

**Проверено:** Swift-сюита `TagTypesTests` (теги в ключевых словах и 0 векторов; снятие правила ставит строку в
очередь и убирает теги; оценка без прослушивания); CLI на живом WAV с INFO-тегами — индексация только по тегам,
`search Testers` находит файл по словам «Night Drive — The Testers — Album One», `status` — 0 векторов; возврат к
полному режиму перечитал файл (правило сработало); живой шелл — `tagTypes ["wav","mp3"]` из UI доехали до
index-service (`note: tags only: …` в логе), 7 файлов / 5 векторов, поиск по тегам в окне находит обе записи.

## После 0.1.6 — ясность настроек, аудио на папку и видимость тегов (0.1.7)

Нашлось на живом сценарии (коллекция ~10 000 треков с обложками): работает, но человеку не видно, что происходит, а
режим аудио живёт глобально. Правки ниже.

1. **Оценка на экране добавления учитывает правило папки.** `estimate` знает только сохранённые `root_rules`, а
   правило новой папки сохраняется по Start indexing — поэтому в оценке 10 000 обложек считаются картинками (часы),
   хотя проход их не тронет. **Решение:** `estimate(folders, code, rules)`; `rules_for()` фильтрует присланные
   правила по оцениваемым папкам (как `apply_setup_folders`), `setup.js` передаёт `rulesObject()`. Проверка: папка
   «10 картинок + 2 mp3», audio = by tags, `tagTypes=mp3` → `files.image` 0, секунды 0.
2. **Аудио на папку — два бита, а не четыре режима.** Правило папки получает **Audio by tags** и **Audio by
   content** (оба по умолчанию включены = сегодняшнее поведение; отдельных чекбоксов «Audio» больше нет — аудио
   включено, если включён хотя бы один бит). Список расширений из настроек — это «какие файлы считаются теговыми»:

   | by tags | by content | файлы из списка | остальное аудио |
   |---|---|---|---|
   | ✓ | ✓ | только теги | содержимое |
   | ✓ | — | только теги | пропуск («audio not in the tag list here») |
   | — | ✓ | содержимое | содержимое |
   | — | — | пропуск | пропуск |

   **Реализация (проверена по коду 2026-11-04):**
   - `Candidate` (`Crawler.swift:4`) получает `tagsOnly: Bool = false`; краулер (он уже знает владельца и
     расширение) ставит его: для `.audio` — `rule.readsAudioByTags && options.tagTypes.contains(ext)`, иначе
     `false`; при `!tags && !content` — leftOut «audio isn't read here», при `tags && !content` и расширении не
     из списка — leftOut «audio not in the tag list here». Остальные виды — `false`.
   - `RootRule` (`Model.swift:96`) получает `audioTags: Bool?`/`audioContent: Bool?` (**опциональные**: нет ключа =
     включено, как в 0.1.6; синтезированный `Codable` иначе потребует поле и сломает старые правила). `kinds`
     по-прежнему включает `audio` (совместимость), UI выводит его из битов.
   - `Indexer.prepare` читает **не** `options.tagTypes`, а флаг строки, поэтому флаг нужно **хранить**:
     `files.tags_only` (`INTEGER NOT NULL DEFAULT 0`) + миграция схемы v6; `FileRecord.tagsOnly`;
     `insert`/`requeue(as:)` пишут, `record()` читает.
   - **Смена битов/списка перечитывает аудио без меты по папкам:** синк уже сравнивает `size/mtime/kind` у
     кандидата и строки — добавляется `row.tagsOnly != file.tagsOnly` → `requeue(as:)`. Это покрывает и смену
     режима папки, и правку глобального списка, и вложенные корни; поэтому `applyTagTypes`, мета `tag_types` и
     `requeueRecordings` **удаляются** (один механизм вместо двух). Миграция v6 заодно ставит `tags_only = 1`
     там, где `json_extract(info,'$.tags') = '1'`, чтобы обновление не перечитывало всю библиотеку.
   - `Estimator` использует `Candidate.tagsOnly` (секунды 0, длительность не спрашивается).
   - **Совместимость:** правило 0.1.6 без аудио не начнёт читать звук (`kinds` без `audio`); правило с `audio` и
     без битов = «оба» (как сейчас); `files.tags_only` для старых строк берётся из миграции.
   - **Пустой список при «by tags»** = ничего не читается: в редакторе подсказка и ссылка на типы; строка папки
     пишет «audio: by tags (none listed)».
3. **Одинаковые слова для одной вещи.** В Rules «Recordings», в окне «Audio», в движке `audio`. Везде «Audio»;
   глобальное поле переименовать в «Audio types read by tags» с пояснением, что оно выбирает файлы, а читать их так
   или иначе решает правило папки. «Не читать вовсе» — это `by content` и `by tags` оба сняты (skip types остаётся
   для «этот тип не читать никогда»).
4. **Теги видны там, где файл выбран.** Сейчас теги — только совпавший фрагмент: в панели подписью строки и текстом
   в превью («why» словами), а в окне таблица без excerpt, и превью аудио показывает плеер (у тегового файла `loc`
   нет, `duration` нет → таймлайн 0:00–0:30 и пустая длительность). **Решение (проверено по коду):**
   `MediaInfo.tags` отдаёт пары ключ→значение (сейчас `[String]`, `Media+Portable.swift:73`);
   `Indexer.audioTags` (`Indexer.swift:826`) кладёт `title/artist/album/album_artist/genre/date` в `info` (текстовый
   сегмент остаётся для FTS). `hit.info` уже доходит до страниц (`SearchService`), а `propertiesOf`
   (`window.js:777`) и facts панели (`panel.js:344`) его читают. Окно: в Properties тегового аудио —
   «artist — album»; в превью вместо `audioMoment` — статичная иконка и блок тегов (плеер остаётся у обычного
   аудио с найденным фрагментом, `window.js:1959`); бейдж «read by tags» в строке/превью. Панель: те же поля в
   facts. Отдельного чипа «by tags» не делаем (решили).
5. **Один клик на добавление.** Settings → Add Folders… открывает окно, где надо нажать ещё раз («Choose Another
   Folder…», уже переименовано). **Решение:** линк сразу открывает системный пикер и, если папки выбраны, окно с
   ними (оценка + Rules) — выбор папки всегда предшествует настройке правила, так что порядок не ломается. Кнопку в
   окне оставить для добавления ещё одной папки.
6. **Проверки:** CDP на Settings и на окне добавления (биты аудио, подсказка пустого списка, оценка с правилом, теги
   в превью/таблице), Swift-тесты: таблица истинности чтения аудио, `info` с тегами, `estimate` с правилами,
   перечитывание папки при смене битов; живой прогон на папке с обложками.

**Сделано 2026-11-04** (0.1.7, ещё не выпущено):

- Движок: `Candidate.tagsOnly` ставит краулер по таблице (причины «audio isn't read here» и «audio not in the tag list
  here»); `files.tags_only` — схема v6, миграция заполняет из `info.tags` (индекс 0.1.6 не перечитывается);
  `FileRecord.tagsOnly`; синк сравнивает флаг и зовёт `requeue(as:)` — мета `tag_types`, `applyTagTypes` и
  `requeueRecordings` удалены; `Indexer.prepare`/`Estimator` читают флаг; `MediaInfo.tags` отдаёт пары, `audioTags`
  кладёт `title/artist/album/album_artist/genre/date` в `info`.
- Шелл: `RootRule.audio_tags/audio_content: Option<bool>` (нет ключа = 0.1.6: как в `kinds`), `clean_rule` выводит
  `audio` из битов и не создаёт правило для «все виды, всё вглубь», `rules_for`/`set_root_rule`/`rule_arguments`
  передают биты, `estimate` принимает правила страницы, `setup_info` отдаёт `tagTypes` и `pending`,
  `choose_folders` сначала открывает пикер (папки приходят в окно событием или через `pending`).
- UI: в обоих редакторах четыре вида + «Recordings by their tags/sound» + подсказка при пустом списке; поле
  переименовано в «Audio types read by tags»; в окне — Properties «artist — album», бейдж «by tags», превью с
  полями вместо плеера; в панели — та же строка в facts.
- Проверено: Swift 152 теста (151, известный symlink-сбой), cargo 66; живой прогон — правило «by tags only» оставило
  2 записи, убрало 5 картинок (`removed 5`, `left_out` 6), 0 векторов, повторный синк `unchanged 2`; поиск «Testers»
  вернул `info: {tags:1, title, artist, album}`, Properties «The Testers — Album One», превью «Read by its tags»;
  переключение правила на «by sound» дало `changed 2` и перечитало обе записи (без reindex); `estimate` с правилом
  страницы — `audio_seconds 0` против `2` у сохранённого «by sound».
- Осталось: клик «Add Folders…» проверен только сборкой/синтаксисом (нативный пикер нельзя нажать из CDP) — нужен
  ручной клик; вложенный выбранный корень по-прежнему не получает правило на экране добавления (только в Settings).
- Исправлено по отчёту с живой библиотеки: теговые строки 0.1.6 хранят в `info` только `"tags":1` (полей нет), из-за
  чего карточка писала «No tags» при видимой теговой строке. Строки с меткой и без `title/artist/album` один раз
  перечитываются (мета `tag_fields`, один ffprobe на запись); до этого карточка показывает совпавшую строку, и в
  карточке есть плеер. Пока идёт это перечитывание, записи на минуты пропадают из выдачи (старый сегмент удаляется
  перед чтением) — один раз, после обновления.

## После 0.1.7 — Rescan и Re-read одной папки (0.1.8)

**Зачем:** синк из трея обходит **все** папки, а иногда нужна одна: диск был отключён, файлы меняли в обход
приложения, или кажется, что содержимое прочитано неверно. Два разных действия, не одно:

**Rescan (сверка).** Протокол helper'а уже умеет `sync [путь]`: движок обходит эту папку как scope, добавляет новые,
удаляет пропавшие, обновляет изменённые (`Indexer.sync` + `pathsToReconcile`); неизменившееся **не перечитывается**.
Нужен только UI: «Rescan» на строке папки в Settings → Folders, под тем же `may_index`, что у watcher'а, со строкой
статуса «Сканирую D:\Music». Ничего не пропадает из выдачи. ~1–2 часа.

**Re-read everything (перечитать всё).** Новый запрос к helper'у (например `reread [paths]`):
`IndexStore.requeue(under:)` ставит в очередь все строки под папкой (сегменты удаляются), затем синк этой папки
(чтобы исчезнувшие файлы не остались `pending` навсегда) и обычный прогон. UI — с подтверждением и **оценкой из
`estimate` для этой папки** (не из констант); прогресс — в существующей полосе. На время перечитывания записи папки
пропадают из выдачи — осознанно; мягкий вариант (держать старые сегменты до замены) требует правок индексатора и
отложен. ~3–4 часа с тестами.

**Скорость (по живой библиотеке):** теги и картинки — это тысячи файлов за минуты; долго только аудио/видео,
читаемые содержимым. Поэтому в диалоге Re-read показываем оценку `estimate` по папке (файлы по видам и секунды), а в
тексте — честное «минуты» для картинок/тегов.

**Тесты:** scoped sync одной папки не трогает другую (Swift: две папки, синк одной, вторая байт-в-байт); `requeue(under:)`
не выходит за папку; UI (CDP): Rescan и подтверждение Re-read; живой прогон: добавить файл в обход watcher'а → Rescan
находит; Re-read теговой папки — минуты, поля и поиск восстанавливаются.

Релиз: 0.1.8 вместе с надёжностью инкремента из `docs/kensaku-ideas-plan.md`.

**Сделано (0.1.8).** `IndexStore.requeue(under:)` (строки под папкой → `pending`, сегменты удаляются), запрос
`reread [JSON путей]` в helper'е: наверху цикла строки ставятся в очередь, затем эта же папка синкается с `changedPaths`
(пропавшие удаляются, чужие папки не обходятся), дальше — обычный прогон. В шелле — `rescan_folder`/`reread_folder`
(проверка `may_read_folders`: модель, не пауза, не «часы»), `chosen_folder` (папка обязана остаться выбранной); в
Settings → Folders — ссылки «Rescan» и «Re-read…» на строке, подтверждение с оценкой (`estimate` по этой папке, файлы и
секунды) и честной оговоркой, что записи пропадают из выдачи, пока читаются. Тесты: `IncrementalSyncTests` — scoped-синк
одной папки не трогает другую, `requeue(under:)` не выходит за папку (11 тестов).

Живая проверка (debug-шелл, `--data`: тестовая теговая папка): свежий helper терял команду — `request` писал её до
`spawn`; исправлено (команда пишется после запуска, а helper без модели применяет sync/re-read и не выходит с командой в
очереди). Второй баг: условие «есть работа без модели» включало `codeSyncRequested`, который при отсутствии code-индекса
не сбрасывается, — цикл крутился на 100 % CPU и не выходил; исправлено проверкой `code != nil`. После правок: Rescan
(`pending: 0`), Re-read (`pending: 2` → два `file` с `tags only` → `done`, `idle`, `exit`), поля в `info` восстановлены,
поиск находит обе записи.

## Фаза 4 (отложено) — плагины

Отложено до реального спроса. Единственная приемлемая архитектура — out-of-process экстракторы по JSON-lines
(как `digup worker`); настройка — маппинг расширение → команда. Не проектировать, пока фаза 3 не покажет спрос.

## Независимые находки (не входят в правило, но чинятся/документируются)

| Находка | Что не так | Что делаем |
|---|---|---|
| `estimate` (`main.rs:451-461`) | не передаёт `--exclude`/`--exclude-ext` | чиним в фазе 1 (Д5) |
| `remove_folder` (`main.rs:2409`) | `Path::starts_with` сравнивает регистр на Windows → осиротевшие `skipped` | общий `inside()` без регистра (Д7) |
| `status.rs` (`:58-66`) | `left_out` терялся на синке с новыми файлами (первый проход) | одна ветка `sync` (Д8), тест |
| `Settings::default()` | serde-дефолты не применяются к `Default::default()`: на первом запуске `zgate` был 0 | поля `Option` + `Settings::gate()` 2.0, тест на `Settings::default()` |
| Watcher и `kinds` | событие неиндексируемого типа просит синк | shortcut в коде + строка в шапке `watcher.rs` |
| `documents/development-guide.md` | устаревшие числа (56 тестов, 133/134, 0.1.1, `website.yml`) | обновлено 2026-11-04 |
| `folder_arguments` в `search-service` | правило могло бы сломать поиск | правила туда не едут (Д4) |

## Обсуждение 2026-11-06 — жизненный цикл папки: переезд, опустение, удаление

Сценарии от владельца. Решения ниже согласованы 2026-11-11; внедрено 2026-11-11 (см. «Сделано» в конце раздела).

### Сценарии

- **S1. Папка переехала целиком** (вырезал/вставил на другой диск, включая саму папку): старый путь исчез,
  vanished-guard (`Indexer.sync`, блок `vanished`) **сохраняет строки** — «Not connected» в списке, ничего не
  потеряно. Решение: **Re-pick** — кнопка на каждой строке папки, **всегда видимая**; диалог → подтверждение
  «старый путь → новый путь, N строк на перепроверку» → prefix-rewrite (`files.path` substr-сравнением — не LIKE:
  в именах папок бывают `%`/`_`; FTS name-строки — они хранят имя и папку как искомый текст, `addNameRow`; ключи
  `rootRules`; `settings.folders`, `skipped`, `code_folders`) → `apply_folders()` (вотчер и аргументы следующего
  helper'а) → существующий `rescan_folder` (0.1.8) сверяет: size/mtime совпали → вектор жив; файла нет → строка
  удаляется; новый файл → индексируется.
- **S2. Содержимое переехало, папка осталась** (пустая на старом месте): vanished-guard НЕ срабатывает (корень
  существует), стартовый полный sync удалил бы все строки → векторы потеряны до того, как пользователь укажет новое
  место. **Дыра, закрывается guard'ом пустой папки** (см. решение).
- **S3. Пользователь удалил ненужные файлы** (хочет очистки индекса): vanished-guard тоже держит строки, Rescan не
  помогает (0 кандидатов), Re-read хуже (requeue → failed-мусор). Designed path — лист исходов (см. решение).
- **S4. Несколько папок, переехала одна** — re-point переписывает только её строки; остальные не тронуты.
- **S5. Скоуп поиска** («красные машины только в папке машин, купальников не надо») — фильтр по префиксу пути поверх
  единого индекса. Не «одна строка SQL»: параметр должен пройти в `Searcher.page` **и** в `kind_totals`,
  `tier_counts`, hidden-страницы, иначе числа на чипах и слои Images врут. Отдельная фича.

### Решения

- **Re-pick всегда доступна и работает с любой целью** — другой диск, съёмный, сетевой, просто другая папка. Старая
  папка может ещё существовать: сценарий «скопировал → переключился на копию → убедился, что всё работает → удалил
  оригинал/отключил диск» — штатный. Кнопка не зависит от «правильной» последовательности событий.
- **Сверка до переписывания.** Re-pick сначала обходит новый корень, по каждому файлу строит старый путь
  (`старыйПрефикс + относительный`), находит строку и сравнивает size/mtime; это тот же обход, который нужен
  rescan'у, — не отдельный spot-check. Переписывание — только при высоком совпадении (все или подавляющее
  большинство); диалог показывает «N из M совпало, K будут перечитаны, J удалены». Пустой или чужой корень — отказ
  без изменений. Так неверный выбор не может уничтожить векторы.
- **Guard пустой папки (только пассивный sync).** Триггер — каталог **физически пуст** (0 записей), а под ним есть
  живые строки. Тогда строки не удаляются, папка помечается «files not found — moved?», Settings предлагает выбор.
  «0 кандидатов» само по себе триггером НЕ является: смена `kinds` или все файлы под исключёнными типами дают те же
  0 кандидатов, но это не переезд — такие строки удаляются штатно (в `leftOut` есть причины).
- **Лист исходов — три варианта:** **Moved → Re-pick**; **Files deleted → удалить строки, папку оставить в
  наблюдении**; **Stop searching → Remove** (строки и папка из настроек). Средний вариант нужен для регулярно
  опустошаемых папок (inbox): без него они либо теряют наблюдение, либо спрашивают вечно. Тот же лист показывается
  для **отсутствующего** корня (S1), а не только кнопка: «Not connected» сам по себе не подсказывает действие.
- **Производные данные при re-point:**
  - `files.path` — `UNIQUE`: если на новом месте уже есть строки (папка уже выбрана), **отказ** с текстом «эта папка
    уже ищется; уберите её из списка или объедините», без `UPDATE OR REPLACE`;
  - FTS name-строки обновляются вместе с `files.path`;
  - вложенные выбранные корни — переписывание по самому длинному префиксу; синхронно правятся `settings.folders`,
    `skipped`, `rootRules`, `code_folders`;
  - после правки — `apply_folders()` (вотчер на новом пути, `set_next_launch` для следующего helper'а), затем rescan;
  - `inode`/`device` переехавших строк обновляются из сверки, когда файл там: иначе cross-volume переезд оставляет
    старый серийник и move-детектирование по inode перестаёт работать.
- **Подсказка против дублей.** Если папку добавляют как новую, а её файлы (относительный путь + size + mtime) уже
  есть в индексе под другим, в том числе отключённым, корнем — предложить «это переезд → Re-pick», а не индексировать
  заново. Условие — по size+mtime, не по имени.
- **Без серийника тома.** Авто-переезд по серийнику отклонён: Re-pick покрывает любой носитель и не гадает;
  серийник выигрывает один клик в узком случае, а стоит новой инфраструктуры, молчаливой правки путей и
  неоднозначности с клонированными томами (серийник копируется). `files.device` остаётся для move-детектирования и
  статистики, не для remap.

### Отвергнутые варианты этого раунда

- **Spot-check перед переписыванием (выборка)** — избыточен: полная сверка по отображению путей даёт ответ и
  использует тот же обход.
- **Авто-remap по серийнику тома** — см. решение о серийнике.
- **Авто-удаление строк пустого корня** — теряет векторы в главном сценарии (переезд коллекции) ради честности в
  частном (реально очищенная папка); лист исходов закрывает оба.
- **Re-pick только при отсутствующей/пустой папке** — ломает сценарий «скопировал → проверил → удалил оригинал»,
  заставляя удалять до проверки.

### Открытые вопросы

- Слияние выдачи нескольких индексов (per-folder индексы, upstream #195) — отложено; portable-индекс с
  относительными путями снял бы нужду в Re-pick для съёмных дисков, но не для переименований.
- Сохраняют ли mtime все инструменты пользователя (Explorer/robocopy — да; проверить реальные).
- Превью — закрыто: они не ключуются путём (UUID-файл на запрос, `PreviewImages.make`), после re-point регенерировать
  нечего; кэш в памяти search-service сбросится при перезапуске.

### Тесты

1. Переезд папки (temp): Re-pick сохраняет векторы (size/mtime), FTS name-строки указывают новый путь, поиск находит.
2. Неверный выбор (другая папка): отказ, строки не тронуты.
3. S2: пустая папка при живых строках → guard и лист; «Files deleted» удаляет строки и **оставляет** папку.
4. Смена `kinds` → строки удаляются, guard не срабатывает (нет ложного «moved?»).
5. Вложенные корни и конфликт `files.path` (папка уже выбрана).
6. Re-pick при живой старой папке (сценарий копии): сверка N из M, затем переписывание.
7. После Re-pick вызван `apply_folders` (вотчер на новом пути, следующий helper с новыми аргументами).

### Сделано (2026-11-11)

- **Движок.** `IndexStore.repointPreview/repoint` (`RepointCounts`): сверка по size/mtime, переписывание через
  `move` (путь, inode/device, name-строка FTS), отказ на занятую или вложенную цель; `delete(under:)` для «Files
  deleted». `SyncSummary.emptyRoots`: пассивный sync пустой папки (0 записей, кроме junk/hidden) с живыми строками не
  удаляет их и отдаёт список в событии `sync`.
- **CLI/шелл.** `digup repick --from/--to [--apply]`, `digup forget <folder>`; шелл: `repick_preview` (нативный выбор +
  сверка без изменений), `repick_apply` (переписывание, перенос путей в `settings.folders/skipped/root_rules/code_*`,
  `apply_folders`, scoped sync), `forget_folder` (строки удаляются, папка остаётся; sync снимает вопрос);
  `Status.emptyRoots` → снапшот.
- **UI.** Постоянная ссылка «Re-pick…» на каждой строке папки (Rescan, Re-read…, Re-pick…, Rules); подтверждение «N из
  M совпало · K перечитать · J нет»; для пустой папки — лист «Moved… / Files deleted / Stop searching». Re-pick работает
  и при живой старой папке.
- **Тесты.** `IndexStoreTests` (`aMovedFolderKeepsItsRows`, `aMoveCountsChangedAndMissingFiles`,
  `aRepointRefusesAnOccupiedOrOverlappingTarget`, `forgettingAFolderRemovesOnlyItsRows`), `IncrementalSyncTests`
  (`anEmptiedFolderKeepsItsRows`, `aRuleThatLeavesOutEveryTypeStillRemovesTheRows`), Rust
  `a_repoint_moves_paths_under_the_old_folder_only`. Живой прогон dev-окна: re-pick → строки и ключи правил переехали
  (3 из 3, 0 изменённых, 0 пропавших); опустение → `emptyRoots` и строка «is empty, but its files are still in the
  index»; «Files deleted» → строки 0, папка осталась, вопрос снят; обратный re-pick + rescan вернул 3 файла.
- **Осталось.** Нативный выбор папки в UI не автоматизируется через CDP (проверены команды вокруг пикера); подсказка
  против дублей при добавлении копии (size+mtime) не внедрена; живой SMB-шары нет.

## Upstream после #188 — что взять (2026-11-11)

Просмотрены issues #193–#206 и PR #189–#203 (автор релизы не делает, обсуждение живое). Новое, что нас касается:

**Берём в работу (по убыванию пользы):**

1. **#191 / #166 — больше 1000 папок.** Открытый PR заменяет OR-выражение диапазонов временной таблицей с индексным
   поиском. У нас та же конструкция `IndexStore.scope` → ломается примерно с 500 папок. Делаем своё: диапазоны
   (после слияния пересекающихся) лежат в `TEMP TABLE`, запросы к `files` джойнят её — каждый диапазон идёт по
   UNIQUE-индексу пути; тест на 1200 корней.
2. **#204 — Windows: скачивание модели падает с `CRYPT_E_REVOCATION_OFFLINE`.** Schannel не может проверить отзыв
   сертификата (корпоративные сети, офлайн). У нас тот же `URLSession`-путь (`FileFetcher`). Делаем: при этой ошибке
   (`isRevocationFailure`) — сообщение и fallback на `curl.exe -L --fail --retry 3 --ssl-no-revoke -C -` (curl есть в
   Windows 10 1803+), прогресс — опросом `.partial`; файл всё равно проверяется по size/SHA.
3. **#196 — исключения по типам на каждую папку.** Поле `skipTypes` в `RootRule` (Swift и settings.rs), в UI — строка
   «Skip types» в редакторе правил (Settings и окно добавления); краулер добавляет типы владельца к глобальным
   (`IndexOptions.excludedExtensions`); причина в `leftOut` — «excluded type»; estimate учитывает через
   `rules_to_arguments`. Старые правила без поля читаются как «ничего не пропускает».
4. **#189 — Windows-пути (UNC, регистр, буква диска).** `FolderSelection`: UNC сохраняет ведущие `//`
   (`standardized`/`realPath`/`crawlPath`), диапазоны путей добавляют вариант с заглавной буквой диска;
   `Arguments.folderURL` не стандартизирует UNC. Живую шару проверить негде — тесты на строках.
5. **#190 — `name:` — отложено** (моё мнение): нужен новый режим запроса через CLI, сервис, окно и MCP, а слова из
   имени и так ищутся обычным запросом (имена — в FTS, модель не нужна). Никакого дефекта не чинит; вернуться после
   жизненного цикла папки.

**Отложено / к обсуждению:**

- **#193/#194 — счётчики вместо агрегатов** (36 с → 2 мс на 1.2M файлов). У нас 5–6 тыс., не болит; вернуться при
  росте индекса: схема с триггерами — цена.
- **#195 — portable-индекс с относительными путями** (`.digup` внутри папки). Меняет архитектуру; снимает Re-pick для
  съёмных дисков, но не для переименований. Держим в уме вместе с per-folder индексами.
- **#200 — text-only старт и медиа-энкодеры по требованию** (~555 МБ экономятся при индексации только текста/тегов).
  Полезно, не срочно.
- **#203 — preflight огромных изображений.** `StoppedFile` уже не даёт очереди встать, но helper всё равно падает на
  таком файле; preflight по размерам/пикселям уберёт сам краш. Взять, если появятся RAW/слоёные TIFF.
- **#206 — сортировка и скоуп выдачи.** Сортировка уже есть в табличном виде; скоуп — это S5 выше.

**Уже у нас:** #199 (перезапуск search helper с новыми папками) — исправлено 2026-11-11 (`set_next_launch`), наш
подход не перезапускает тёплый процесс; #172 (пароль-OOXML) — guard есть; #160/#162 (MCP, Find similar) — есть.

**Сделано (2026-11-11):** #191 (диапазоны в `TEMP TABLE` + слияние, тест на 1200 корней), #204 (распознавание
`CRYPT_E_REVOCATION_OFFLINE` + fallback на curl, тест), #196 (`skipTypes` в `RootRule`, краулере, Settings и окне
добавления; тесты движка и аргументов), #189 (UNC с ведущими `//`, заглавная буква диска в диапазонах, `folderURL`
не ломает UNC; тесты на строках — живой SMB-шары не было). #190 отложено.

## Порядок работ и релизы

1. Фаза 1 — сделана 2026-11-04 (см. 1.8), в общей сборке `0.1.6`.
2. Фаза 2 — сделана 2026-11-04 (см. выше), `0.1.6`.
3. Фаза 3 — сделана 2026-11-04 (см. выше), `0.1.6`.
4. Пакет из upstream — сделан 2026-11-11: #191 scope, #204 загрузка модели на Windows, #196 исключения на папку,
   #189 UNC/буква диска; #190 отложено.
5. Жизненный цикл папки — сделан 2026-11-11 (см. «Сделано»): Re-pick, guard пустой папки, лист исходов.
6. Фаза 4 (плагины) — по спросу.

Каждая фаза: полные тесты; `evals` — когда меняется ранжирование (фаза 2 — только на не-Standard профилях, фаза 3 —
нет: теговые записи в meaning-выдачу не попадают). Ручной прогон на реальной библиотеке — для всего, что трогает пути
или индекс.

## Риски и их обработка

- **Смешанные правила вложенных корней** — владелец = ближайший выбранный корень, кэш по каталогам (Д1), тест 4.
- **Правило осиротело** (папка удалена) — `remove_folder`/`apply_setup_folders` чистят `root_rules`; ключ
  сверяется через `same_path`.
- **`--root-rule` в dev-запуске** (`--roots` задаёт корни флагом, settings-папок нет): правила из Settings не едут.
  Правила и корни всегда из одного источника; задокументировано в шапке `settings.rs`.
- **Производительность**: фильтр по выбранным корням один раз на каталог (кэш), файлы папок без правил не платят
  ничего; shallow снимает целые поддеревья с обхода — быстрее, чем сейчас; watcher без рекурсии — дешевле.
- **leftOut-репорт**: две новые причины, переводы в `reasonLines`.
- **Правило на папке, которой больше нет**: `crawlPath` уводит путь к выжившему предку; правило просто не
  совпадёт, индекс не тронется.
- **Re-pick и конфликт путей**: если новая папка уже выбрана — отказ; подсказка «это переезд» при добавлении
  копии — по size+mtime, не по имени.
- **Смена правила во время индексации**: `apply_folders` зовёт `run_index`, но `may_index` не пускает, пока идёт
  текущий проход; правило доедет со следующим синком (любое изменение файла или завершение прохода) — так же ведут
  себя skip types и правила папок.
