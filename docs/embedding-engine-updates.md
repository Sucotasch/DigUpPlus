# Обновления движка embedding-модели

**Последняя проверка:** 2026-12-16 (ручная, через `digup engine-updates`).  
**Зачем документ:** не забывать проверять две закреплённые части движка и знать порядок безопасного обновления.

## Что закреплено сейчас

| Часть | Где закреплено | Текущее значение |
|---|---|---|
| Runtime llama.cpp | `scripts/build-llama.sh` (`TAG`, `COMMIT`), `Vendor/llama/BUILD` | `b13368`, commit `7b923e60af99239b876f33c192b736623ab573cf` (2026-12-16) |
| Модель EmbeddingGemma 2 GGUF | `Sources/DigUpKit/ModelFiles.swift` (`repository`, `revision`, `text`, `media`) | `ggml-org/embeddinggemma-2-GGUF`, revision `6ea3e3a309d12a4779cfda98b8c19800d2d5da71` (2026-11-01) |
| Размеры для shell | `shell/src-tauri/src/models.rs` (`MODEL_FILES`, `MODEL_BYTES`) | `embeddinggemma-2-Q8_0.gguf` 309 855 456; `mmproj-embeddinggemma-2-Q8_0.gguf` 554 821 056 |

## Результат проверки 2026-12-16: обновление принято

- **llama.cpp:** собрана `b13368` (Windows CUDA, `scripts/build-llama.sh`; сборка и `ReferenceVectorTests` прошли).
  В диапазоне `b12540 → b13368` 828 коммитов; из важного для нашего helper: `mtmd` возвращает ошибку вместо abort
  на коротком аудио и неверных preproc-тайлах (#34578), декодирование картинок переведено со stb на Wuffs (#34268),
  ускорен общий аудио-FFT (#32815), исправлен cast F32 K/V перед attention-permutation (#34737), плюс много
  CUDA/CPU-ускорений. Векторы `ReferenceVectorTests` (текст, PNG-скриншот, JPEG, аудио, батч картинок) прошли против
  эталона `vectorVersion = 1`; `vectorVersion` не поднимался.
- **Модель:** `ggml-org/embeddinggemma-2-GGUF` main — `6ea3e3a309d12a4779cfda98b8c19800d2d5da71` (2026-11-01).
  - `embeddinggemma-2-Q8_0.gguf` не изменился (размер и SHA-256 те же);
  - `mmproj-embeddinggemma-2-Q8_0.gguf` изменён: было 554 821 024 / `c4a8a52691ecef40618438928bdf9e68379b854e24166f292592353db0aab64f`,
    стало 554 821 056 / `0531309472a6bc6f4b146c3736eee7795ec9db1903c25490d3c937490cef6dd8`.
  - Сравнение GGUF: все 963 тензора совпадают по именам, формам, типам и SHA-256 байтов; добавлено только
    метаданное `clip.use_gelu = true` (и `data_offset` сдвинут на 32 байта). `b12540` для `gemma4v` уже принудительно
    ставит `FFN_GELU`, так что новые файлы дают те же векторы; `ReferenceVectorTests` с новым `mmproj` тоже прошли.
  - `revision` входит в `WorkerInfo.vectorSource` (`google/embeddinggemma-2@bfcd298…` → `@6ea3e3a…`), поэтому старый
    индекс с этой ревизией моделью больше не смешивается и требует переиндексации. На этапе активной разработки (нет
    пользователей и больших реальных индексов) это приемлемо; `vectorVersion` остаётся `1`.
- `google/embeddinggemma-2` после `914f7f8` менялся только README (вес модели не менялся).
- **После обновления** `digup engine-updates`: `model.updateAvailable = false`; `runtime.current = b13368`,
  `runtime.latest = b13373` (следующий дневной тег, +5 коммитов: Vulkan-шейдер snake, MoE-cache, Qwen4 convert и
  server disk cache — к нашему embedding-пути отношения не имеют; не догоняем).

## Как работает проверка в приложении

- **Settings → Storage → Model → Check for Updates** (кнопка рядом с Check Files) или `digup engine-updates`.
- Только по нажатию/команде; автоматических сетевых запросов нет. Ничего о файлах пользователя не отправляется.
- Запросы: GitHub Atom-лента `github.com/ggml-org/llama.cpp/releases.atom` (ищет максимальный тег `b<число>`; обычный
  `/releases` API иногда отдаёт HTTP 403 по лимиту IP), Hugging Face `api/models/ggml-org/embeddinggemma-2-GGUF` и
  `/tree/main` (сравнивает размеры и LFS SHA-256 двух Q8_0 файлов с закреплёнными).
- Ответ: `runtime {current, latest, updateAvailable, url}`, `model {current, latest, updateAvailable, changedFiles, url}`, `errors`.
  UI показывает коротко: `Update available — llama.cpp b… (here b…); model files: …` и кнопку **Open Releases**, либо
  `Up to date: llama.cpp b…, model …`, либо ошибку сети.
- Живой CDP-прогон 2026-12-16 до обновления: кнопка видима в Settings → Storage; после нажатия показано
  `Update available — llama.cpp b13368 (here b12540); model files: mmproj-embeddinggemma-2-Q8_0.gguf.` и кнопка
  Open Releases.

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
  Принято: `b13368` + ревизия `6ea3e3a…`; сборка Windows CUDA и `ReferenceVectorTests` прошли; модель и веса не менялись,
  изменилось только метаданное `clip.use_gelu`; ревизия меняет `vectorSource`, нужна переиндексация.
