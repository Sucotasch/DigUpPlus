# Обновления движка embedding-модели

**Последняя проверка:** 2026-12-16 (ручная, через `digup engine-updates`).  
**Зачем документ:** не забывать проверять две закреплённые части движка и знать порядок безопасного обновления.

## Что закреплено сейчас

| Часть | Где закреплено | Текущее значение |
|---|---|---|
| Runtime llama.cpp | `scripts/build-llama.sh` (`TAG`, `COMMIT`), `Vendor/llama/BUILD` | `b12540`, commit `95b09b62beb95c40fc6b317a0c1473c27b5f27fa` (2026-11-19) |
| Модель EmbeddingGemma 2 GGUF | `Sources/DigUpKit/ModelFiles.swift` (`repository`, `revision`, `text`, `media`) | `ggml-org/embeddinggemma-2-GGUF`, revision `bfcd298762cc34d0357ece5ebdd31791a3a374d8` |
| Размеры для shell | `shell/src-tauri/src/models.rs` (`MODEL_FILES`, `MODEL_BYTES`) | `embeddinggemma-2-Q8_0.gguf` 309 855 456; `mmproj-embeddinggemma-2-Q8_0.gguf` 554 821 024 |

## Результат проверки 2026-12-16

- **llama.cpp:** есть более новые сборки. `/releases/latest` даёт стабильный `v1.1.1` (2026-12-04), а Atom-лента релизов —
  ежедневные `b…` сборки, последняя на момент проверки **`b13368`** (2026-12-16, bump до `1.2.0`). Закреплён `b12540`.
  Обновление **не принято автоматически**: его нужно собрать и прогнать `ReferenceVectorTests` — возможна смена векторов/индекса.
- **Модель:** `ggml-org/embeddinggemma-2-GGUF` main — `6ea3e3a309d12a4779cfda98b8c19800d2d5da71` (2026-11-01).
  - `embeddinggemma-2-Q8_0.gguf` не изменился (размер и SHA-256 те же);
  - `mmproj-embeddinggemma-2-Q8_0.gguf` изменился: было 554 821 024 / `c4a8a52691ecef40618438928bdf9e68379b854e24166f292592353db0aab64f`,
    стало 554 821 056 / `0531309472a6bc6f...` (полный SHA-256 брать из HF LFS oid при обновлении).
- `google/embeddinggemma-2` после `914f7f8` менялся только README (вес модели не менялся).

## Как работает проверка в приложении

- **Settings → Storage → Model → Check for Updates** (кнопка рядом с Check Files) или `digup engine-updates`.
- Только по нажатию/команде; автоматических сетевых запросов нет. Ничего о файлах пользователя не отправляется.
- Запросы: GitHub Atom-лента `github.com/ggml-org/llama.cpp/releases.atom` (ищет максимальный тег `b<число>`; обычный
  `/releases` API иногда отдаёт HTTP 403 по лимиту IP), Hugging Face `api/models/ggml-org/embeddinggemma-2-GGUF` и
  `/tree/main` (сравнивает размеры и LFS SHA-256 двух Q8_0 файлов с закреплёнными).
- Ответ: `runtime {current, latest, updateAvailable, url}`, `model {current, latest, updateAvailable, changedFiles, url}`, `errors`.
  UI показывает коротко: `Update available — llama.cpp b… (here b…); model files: …` и кнопку **Open Releases**, либо
  `Up to date: llama.cpp b…, model …`, либо ошибку сети.
- Живой CDP-прогон 2026-12-16: кнопка видима в Settings → Storage; после нажатия показано `Update available — llama.cpp
  b13368 (here b12540); model files: mmproj-embeddinggemma-2-Q8_0.gguf.` и кнопка Open Releases.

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
1. Скачать новые файлы из нового revision, проверить размер и SHA-256 (LFS oid).
2. Обновить `ModelFiles.revision`, `text`/`media` размеры и SHA-256, а также `MODEL_BYTES` в `shell/src-tauri/src/models.rs`.
3. Учесть, что `revision` входит в `WorkerInfo.vectorSource`: смена модели/ревизии обычно требует переиндексации;
   проверить `ReferenceVectorTests`, `digup eval`, затем обновить заметки о совместимости индекса.
4. Для пользователя обновление приходит с новым релизом DigUp Plus; старые файлы модели можно скачать/проверить кнопками
   Storage, после чего `Delete Old Files` cleans up прежнюю папку.

## История проверок

- 2026-12-16: `b12540` → доступна `b13368`, модель `bfcd298…` → main `6ea3e3a…`, изменён `mmproj-embeddinggemma-2-Q8_0.gguf`.
  Не обновляли: сначала нужно решение по проверке векторов/переиндексации.
