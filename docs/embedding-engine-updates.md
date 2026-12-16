# Обновления движка embedding-модели

**Последняя проверка:** 2026-12-16 (ручная, через `digup engine-updates`).  
**Зачем документ:** не забывать проверять две закреплённые части движка и знать порядок безопасного обновления.

## Что закреплено сейчас

| Часть | Где закреплено | Текущее значение |
|---|---|---|
| Runtime llama.cpp | `scripts/build-llama.sh` (`TAG`, `COMMIT`), `Vendor/llama/BUILD` | `b13368`, commit `7b923e60af99239b876f33c192b736623ab573cf` (2026-12-16) |
| Модель EmbeddingGemma 2 GGUF | `Sources/DigUpKit/ModelFiles.swift` (`repository`, `revision`, `text`, `media`) | `ggml-org/embeddinggemma-2-GGUF`, revision `bfcd298762cc34d0357ece5ebdd31791a3a374d8` (2026-10-06) |
| Размеры для shell | `shell/src-tauri/src/models.rs` (`MODEL_FILES`, `MODEL_BYTES`) | `embeddinggemma-2-Q8_0.gguf` 309 855 456; `mmproj-embeddinggemma-2-Q8_0.gguf` 554 821 024 |

## Результат проверки 2026-12-16: обновлён движок, модель остаётся на прежней ревизии

- **llama.cpp:** собрана `b13368` (Windows CUDA, `scripts/build-llama.sh`; сборка и `ReferenceVectorTests` прошли).
  В диапазоне `b12540 → b13368` 828 коммитов; из важного для нашего helper: `mtmd` возвращает ошибку вместо abort
  на коротком аудио и неверных preproc-тайлах (#34578), декодирование картинок переведено со stb на Wuffs (#34268),
  ускорен общий аудио-FFT (#32815), исправлен cast F32 K/V перед attention-permutation (#34737), плюс CUDA/CPU-ускорения.
  `vectorVersion` остаётся `1`; `ReferenceVectorTests` проходят.
  Более новые daily-сборки (`b13373`, `b13374`) отличаются только Vulkan-шейдером, MoE-кэшем экспертов, экспортом
  Qwen4 DFlash, disk cache в llama-server и тестами — к нашему embedding-пути отношения не имеют, не догоняем.
- **Модель:** `ggml-org/embeddinggemma-2-GGUF` main — `6ea3e3a309d12a4779cfda98b8c19800d2d5da71` (2026-11-01),
  но **ревизия не поднимается**:
  - `embeddinggemma-2-Q8_0.gguf` не изменился;
  - `mmproj-embeddinggemma-2-Q8_0.gguf` в новом upload: 554 821 056 / `0531309472a6bc6f4b146c3736eee7795ec9db1903c25490d3c937490cef6dd8`
    против прежнего 554 821 024 / `c4a8a52691ecef40618438928bdf9e68379b854e24166f292592353db0aab64f`.
  - Сравнение GGUF: все 963 тензора совпадают по именам, формам, типам и SHA-256 байтов; добавлено только
    метаданное `clip.use_gelu = true`. `gemma4v` в llama.cpp и так принудительно ставит `FFN_GELU`, поэтому векторы
    одинаковые. Это означает, что новый файл не даёт улучшения, а смена `revision` в `ModelFiles` меняет
    `WorkerInfo.vectorSource` и ломает совместимость со старым индексом и установленной моделью.
  - `ModelFiles.compatibleMedia` принимает новый `mmproj` как совместимую альтернативу (при проверке размера и SHA-256),
    shell (`COMPATIBLE_MEDIA_BYTES`) тоже; `engine-updates` не считает его обновлением. Основные загрузка/манифест
    остаются на ревизии `bfcd298…`; старая модель, новый `mmproj` и старый индекс работают без переиндексации.

## Как работает проверка в приложении

- **Settings → Storage → Model → Check Engine Status** (кнопка `engine-update-check`) или `digup engine-updates`.
- Только по нажатию/команде; автоматических сетевых запросов нет. Ничего о файлах пользователя не отправляется.
- Запросы: GitHub Atom-лента `github.com/ggml-org/llama.cpp/releases.atom` (ищет максимальный тег `b<число>`; обычный
  `/releases` API иногда отдаёт HTTP 403 по лимиту IP), Hugging Face `api/models/ggml-org/embeddinggemma-2-GGUF` и
  `/tree/main` (сравнивает размеры и LFS SHA-256 двух Q8_0 файлов с закреплёнными; для `mmproj` принимает и
  `compatibleMedia`).
- Ответ CLI: `runtime {current, latest, updateAvailable, url}`, `model {current, latest, updateAvailable, changedFiles, url}`, `errors`.
- UI не показывает «Update available» и не открывает сторонние релизы: проверка носит справочный характер.
  Она пишет: `This version includes llama.cpp b13368, model bfcd298. Upstream llama.cpp has a newer daily build
  (b13374); engine updates arrive with a new DigUp Plus release.` (или `No newer engine or model changes.`).
  Кнопки обновления/перехода в GitHub у проверки нет; обновление самого приложения — в меню/General.

## Что происходит, если модель не готова при запуске

- Статус больше не зависает на `Starting…`: при `missing`/`unavailable` строка говорит
  `Model files aren't ready — open Settings → Storage` (или `Model folder unavailable — open Settings → Storage`),
  а caveat — `Matching words only: the model isn't available`.
- При ручном запуске (не `--at-login`, не shortcut) с неполной/несовместимой моделью открывается **Settings → Storage**
  вместо окна с непонятным статусом.
- Storage различает `Not installed` (файлов нет) и `Files don't match this version` (файлы есть, но не того размера),
  показывает, какой файл найден какого размера и какой ожидается, и кнопки **Download Model…** / **Use Model Files…**.
- Кнопка копирования ссылок называется **Copy Model Download Links** (копирует две ссылки на GGUF-файлы).

## Порядок обновления

### llama.cpp
1. Взять новый `TAG` и его `COMMIT` в `scripts/build-llama.sh`; `Vendor/llama/BUILD` пересоберётся.
2. Пересобрать runtime (`scripts/build-llama.sh`, при необходимости Windows DLL/бэкенды) и helper.
3. Запустить `ReferenceVectorTests`:
   - тест проходит — векторы те же, индекс сохраняется;
   - не проходит — не принимать молча: либо оставить старый тег, либо поднять `LlamaEmbedder.vectorVersion`, переписать
     эталонные векторы (`DIGUP_WRITE_REFERENCE=1`) и понимать, что весь индекс нужно переиндексировать.
4. Прогнать `digup eval` до/после на репрезентативных запросах.

### Модель (GGUF)
1. Скачать новые файлы из нового revision, проверить размер и SHA-256 (LFS oid) и сравнить тензоры с текущими.
2. Если тензоры и векторы те же (как у метаданного `clip.use_gelu`), **не менять** `revision`: добавить файл в
   `ModelFiles.compatibleMedia` / `COMPATIBLE_MEDIA_BYTES`, чтобы он принимался без переиндексации.
3. Если веса/векторы изменились — поднять `ModelFiles.revision`, обновить `text`/`media` и `MODEL_BYTES`, проверить
   `ReferenceVectorTests`, `digup eval` и предупредить о переиндексации; старые файлы не должны молча ломать запуск.

## История проверок

- 2026-12-16: `b12540` → `b13368` принято (Windows CUDA, `ReferenceVectorTests` прошли).
  Новый `mmproj` из main `6ea3e3a…` — метаданное `clip.use_gelu`, тензоры те же; принят как `compatibleMedia`,
  ревизия модели остаётся `bfcd298…`, переиндексация не нужна. Проверка движка/модели переделана в справочную,
  статус и Storage объясняют несовместимые/отсутствующие файлы.
