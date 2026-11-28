# Теги и промпты (0.1.27)

Ветка: `feature/tags`. Схема индекса: **12** (обратная совместимость с 0.1.26 отсутствует: новый индекс
открывается только новой версией; `--reindex` теги сохраняет).

## Решения

- Теги живут в `index.sqlite` (`tags`, `file_tags`), а не в медиафайлах. Правка тега не меняет `mtime`/`size`
  и не запускает переиндексацию. `--reindex` сохраняет теги; удаление индекса — теряет (экспорт в XMP/sidecar
  остаётся отдельной задачей).
- Точный фильтр: чип в боковой панели ставит `state.tag`; пустой запрос + тег — список всех файлов с тегом,
  без модели. Текст + тег — обычный поиск только среди помеченных. Счётчики чипов считаются по тому же набору.
- Встроенные теги (`XMP dc:subject`, `lr:hierarchicalSubject`, IPTC 2:25, EXIF XPKeywords) импортируются с
  `source=embedded` и в этой версии **read-only**. Свои теги — `source=user`; добавление того же имени поверх
  встроенного делает его пользовательским. Переименование/удаление тега — в менеджере.
- Промпты: порт поведения Image Sorter (`metadata.rs`) — A1111 `parameters`, ComfyUI `prompt`/`workflow`
  (включая `resource-stack` и `smZ CLIPTextEncode`), bare ComfyUI graph, SwarmUI/NovelAI JSON, JPEG
  `UserComment` (`UNICODE\0` + UTF-16BE/LE), PNG `tEXt`/`iTXt`. Positive пишется в сегмент `.prompt` (keyword
  search) и в `info.ai_*`; отрицательный и params — только для панели. Слова промпта — **подсказки**, не автотеги.
- VLM/captioning, face-модели, газеттир и zero-shot в этой версии не используются.

## Данные

```sql
CREATE TABLE tags(id INTEGER PRIMARY KEY, name TEXT NOT NULL, key TEXT NOT NULL UNIQUE);
CREATE TABLE file_tags(
  file INTEGER NOT NULL REFERENCES files(id) ON DELETE CASCADE,
  tag INTEGER NOT NULL REFERENCES tags(id) ON DELETE CASCADE,
  source TEXT NOT NULL DEFAULT 'user',
  PRIMARY KEY(file, tag));
CREATE INDEX file_tags_tag ON file_tags(tag);
```

`key` — Unicode lower-case с схлопнутыми пробелами: `Тест` и `тест` — один тег. Теги привязаны к `files.id`,
поэтому переезд/`--reindex` их сохраняет; удаление файла/папки уносит связи.

## Что изменено

- `IndexStore`: schema 12, CRUD тегов, `tagCounts`, `taggedIDs`, `replaceEmbeddedTags`, rename/merge/delete.
- `Searcher`: `page(..., tag:)` фильтрует до подсчётов; `tagged(...)` — tag-only без энкодера; `SearchHit.tag`
  даёт панели причину «Has the tag».
- `EXIF`/`MetadataFormats`/`GenerationMetadata`: XMP (FoundationXML), IPTC APP13, XPKeywords, PNG chunks,
  JPEG XMP/UserComment/COM; разбор промптов и тегов.
- `Indexer`: теги/промпт сохраняются и для картинок с `looks=0`; промпт-сегмент и `info.ai_*`.
- Shell: `ask` ops `tags`/`tag_counts`; `file_operation` kind `tags` (единственный путь записи); UI —
  чипы в панели, add/remove, `Tag…` на batch, менеджер, клик по тегу как фильтр.
- MCP: `search.tag`, tool `tags` (read-only); CLI: `digup tags`, `digup search --tag`.

## Favorites и recent

`favoriteTags` и `recentTags` — оконные предпочтения в `localStorage` (как `frameFolder`), не данные индекса:
избранные теги сортируют автодополнение и показываются строкой в боковой панели; recent двигается при
фильтре/добавлении. Они переживают перезапуск окна; при удалении тега из индекса просто перестают находиться.
Клик по строке Favorites/Recent добавляет тег файлу, а не только фильтрует.

## Подсказки из имён папок/файлов (следующий PR)

Имена — только **подсказки**, никогда не авто-теги. Отсечение:

1. Нормализация: extension, ` (n)`, ` - Copy`, даты, UUID, длинные числа, `IMG_/DSC_/PXL_`, YouTube-шаблоны
   `maxresdefault`/`hqdefault`/`sddefault`/`mqdefault`, `thumbnail`, `image`, `img`, `photo`, `pic`,
   `screenshot`, `download`, `untitled`, `default`, `cover`, `wallpaper`, `sample`, `final`, `edit`.
2. **Document frequency** по всему индексу: токен, встречающийся более чем в ~2% файлов (или >200), не
   предлагается. Это убивает `maxresdefault` даже без deny-list и ловит новые шаблоны.
3. IDF по выделению: вес = частота в выбранных × `log(N/df)`; для batch токен должен быть хотя бы в двух
   выбранных файлах. Borrowed folder name — только ближайший осмысленный сегмент, не весь путь и не `Youtube`.
4. Лексика: 3–40 символов, ≥2 буквы, доля букв ≥0.6, не хеш/ID, не одно повторяющееся слово; case-insensitive
   дедуп; если токен уже есть в тегах — показывать как существующий тег, а не создавать дубль.
5. Показывать источник («folder», «file», «prompt») и не больше 8–12 подсказок; пользователь принимает каждую.

## Проверки

- Swift: 257 тестов, только известный Windows symlink-тест падает; `TagsTests` (schema/CRUD/фильтр/tag-only),
  `PromptMetadataTests` (12 prompt-фикстур + 2 контроля; 20 tag-фикстур).
- Rust: 120 passed. UI: `node --check` всех `shell/ui/*.js`.
- Скопированный рабочий индекс (`D:\Works\DigUpPlus\Index`) миграция 11→12: 6 044 строки, теги не мешают.
- CDP: `synthmark` → 7, уникальный → 1, отсутствующий → 0; add/remove и batch; промпт-поиск находит
  `Eldritch` (сегмент `.prompt`).
- Регрессия промптов на консистентной копии рабочего индекса: 10/10 обычных запросов top-10 совпали;
  «Eldritch» добавляет промпт-файл, «fox girl» меняет порядок — это и есть новые данные.
- Теги не меняют файлы: после CDP add/remove/batch SHA-256 и размеры всех фикстур совпадают с манифестом.

## Осталось

- Официальный `digup eval` требует `~/DigUpTestbed` (на этой машине его нет); использован A/B на копии
  рабочего индекса.
- Экспорт тегов в XMP/sidecar и опциональная embedded-запись — отдельный PR (там же mtime/ctime и snapshot
  `size/mtime`).
- Релиз 0.1.27: упаковка, release notes про schema 12, обновление AGENTS/knowledge.
