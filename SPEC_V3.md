# StudioHub Release 3 — AI Vocal & Mix Lab

Эта спецификация задаёт общие контракты для Milestones 3.1–3.7 и финальной интеграции T3.8. Перед реализацией каждый worktree сверяет контракт через `git show main:SPEC_V3.md`. Изменения общих форматов сначала фиксируются в этом документе в `main`. Статусы задач ведутся в [TASKS.md](TASKS.md), инварианты платформы заданы в [AGENTS.md](AGENTS.md), действующий протокол разделения описан в [Worker/README.md](Worker/README.md).

## 1. Unified Memory Guard

Целевая конфигурация — M1 Pro с 16 GB unified memory, macOS Tahoe 26.7.3, Logic Pro 13 и внешний SSD. Для допуска стадии измеряем полный пик памяти её процессов, включая веса, тензоры, аллокаторы, рабочие буферы и, при обучении, градиенты и состояние оптимизатора. Системный footprint и счётчики GPU фиксируем отдельно, учитывая общую физическую память.

- **Suno Rescue, Voice Lab и DAW Remake ориентируются на 7 GB физической памяти и до 7 GB Metal.** GB означает `10^9` байт. Для Metal берём минимум рабочего бюджета и рекомендации устройства. На M1 Pro 16 GB рекомендация составляет 12.7 GB, так что 7 GB соответствует примерно 55%. При приближении к бюджету воркер освобождает кэши. Для встроенных стадий применяется аварийный предел 8.5 GB при устойчивом превышении текущего суммарного footprint. Уровень давления macOS `warn` допускает запуск и обработку. Уровень `critical` завершает стадию с `memory_budget_exceeded`. Измеренные профили Voice Lab могут задавать собственный лимит до 8.5 GB. Creative AI и Mix Matcher используют бюджеты своих профилей. [MLX device_info](https://ml-explore.github.io/mlx/build/html/python/_autosummary/mlx.core.device_info.html), [Apple Metal working set](https://developer.apple.com/documentation/metal/mtldevice/recommendedmaxworkingsetsize).
- `PYTORCH_MPS_HIGH_WATERMARK_RATIO=0.0` **запрещён**, включая унаследованное окружение. Стартовый MPS-профиль задаёт положительный лимит аллокатора до загрузки весов, в пределах бюджета стадии и `torch.mps.recommended_max_memory()`. [PyTorch 2.15 MPS environment variables](https://docs.pytorch.org/docs/2.15/mps_environment_variables.html).
- **Строго одна модель в памяти на весь конвейер Worker.** Общая очередь допускает одну модельную стадию, `batch_size = 1` и `--cache_clear_policy aggressive` для рантаймов с этим флагом. Энкодер, F0, конвертер, вокодер и реставратор передают друг другу промежуточные файлы на SSD. Предпочтителен subprocess-per-stage с ожиданием выхода и освобождением ресурсов до загрузки следующих весов. При работе в одном процессе синхронизируем активный рантайм, освобождаем результаты, граф, оптимизатор и ссылки на модель, затем выполняем `del model`, `gc.collect()`, `mx.clear_cache()` и `torch.mps.empty_cache()` для задействованных рантаймов. Если освобождение памяти нельзя подтвердить, используем отдельный процесс. RT-слот AU содержит одну малую модель из §2 и учитывается в памяти, оставленной DAW.
- Приоритет прошедших проверку профилей для конкретной операции — MLX → `audio.cpp` Metal → ONNX Runtime `CoreMLExecutionProvider` → PyTorch MPS. Профиль фиксирует версию модели, форму входа, backend и измеренный пик. ACE-Step передаёт эмбеддинги и латенты между последовательными стадиями text encoder, DiT и VAE. CPU offload также занимает unified memory. Для конвейера без подходящего профиля возвращается `unsupported_backend`. [ONNX Runtime Core ML EP](https://onnxruntime.ai/docs/execution-providers/CoreML-ExecutionProvider.html), [ACE-Step 1.5](https://github.com/ace-step/ACE-Step-1.5).
- Анализ заголовков аудио доступен во время записи. `StudioMLBridge` откладывает запуск фоновых задач во время активной записи и использует существующие `SIGSTOP` / `SIGCONT` для группы процессов уже запущенной задачи. Отмена пользователя или исчезновение SSD передаются группе через `SIGTERM`. Для приостановленной группы после `SIGTERM` посылается `SIGCONT`, чтобы стадия освободила ресурсы. За томом следит DiskArbitration.

### PyTorch 2.15 MPS

- STFT, iSTFT, Mel, F0, вокодеры (включая BigVGAN v2) и вся стадия UniverSR работают в `fp32`. Комплексный путь использует `complex64`. Явно приводим входы, окна и нужные веса к соответствующим типам и оборачиваем спектральные операции, включая комплексные `einsum`, в `torch.autocast('mps', enabled=False)`. Для неподдерживаемого оператора выбираем проверенный FP32-профиль в рамках того же бюджета. UniverSR сохраняет FP32 в своём vocoder-free пути. [PyTorch AMP](https://docs.pytorch.org/docs/2.15/amp.html), [BigVGAN](https://github.com/NVIDIA/BigVGAN), [UniverSR](https://github.com/woongzip1/UniverSR).
- Обрабатываем звук чанками **10–15 с**, по умолчанию 10 с, с **2 с Hann overlap-add**. Apollo и UniverSR в Suno Rescue при нехватке памяти могут повторить стадию с чанками 6 с, затем 4 с. Шаг равен длине чанка минус перекрытие. Последний чанк покрывает конец входа. Если он неполный, дополняем нулями до полной длины. Сохраняем число действительных сэмплов, сшиваем перекрытия комплементарными половинами окна Hann и удаляем паддинг после сшивки. Внешние края без пары для перекрытия имеют единичный вес. Для ресэмплинга без изменения длительности результат содержит ровно `round(input_frames * output_sr / input_sr)` кадров.
- Для затронутых операций `Conv1d` проверяем форму на конкретной сборке MPS. Исторический барьер **65 536** в PyTorch относится к `out_channels`. Чанк 10 с при 48 kHz содержит 480 000 сэмплов. Если у конкретного Metal-ядра есть ограничение временной оси, применяем внутренние плитки с контекстом receptive field. При ограничении `out_channels` используем проверенное разбиение выходных каналов или другой backend. Стыки плиток и форма выхода сверяются с FP32-эталоном. [Отчёт PyTorch о Conv1d и версиях macOS](https://github.com/pytorch/pytorch/issues/152278).
- Few-shot обучение выполняется в отдельной стадии. До регистрации параметров Adam обеспечиваем их `.contiguous()`. Перед каждым `optimizer.step()` приводим градиенты и загруженные тензоры состояния Adam к contiguous layout с сохранением идентичности параметров. В профиле измеряем пик вместе с временными копиями.

## 2. StudioHubPresetJSON

**Производитель** — T3.5 `mix_matcher`. **Потребители** — T3.1 `StudioHubVocalStripAU`, эталонный офлайн-рендер T3.5 и опциональный пост-DSP T3.3. Пользовательские и заводские пресеты используют этот же формат. `AppGroup/` обозначает контейнер подписанной группы из §5.

| `scope` | Путь | Назначение |
| --- | --- | --- |
| `vocal` | `AppGroup/vocal_presets/<id>.json` | Пресет вокального канала |
| `mix` | `AppGroup/presets/<id>.json` | Пресет для микса |

Обе области используют одну схему версии `1`, включая порядок DSP. AU читает обе области. `AppGroup/presets/state.json` зарезервирован за существующим Meter AU. `id` совпадает с именем файла без расширения и соответствует `[a-z0-9][a-z0-9_-]{0,63}`. Значение `state` зарезервировано. `name` — непустая строка для интерфейса.

Ниже полный эталон структуры v1. Все показанные поля обязательны, включая поля отключённых эффектов. JSON кодируется в UTF-8, без повторных и неизвестных ключей. Числа конечны, значения вне диапазона и неизвестная версия отклоняются при импорте. `null` допустим только для `saturation.model_id`.

```json
{
  "schema_version": 1,
  "id": "neutral-vocal",
  "name": "Neutral Vocal",
  "scope": "vocal",
  "input_gain_db": 0,
  "output_gain_db": 0,
  "eq": {
    "enabled": false,
    "bands": [
      {"type": "low_shelf", "frequency_hz": 90, "gain_db": 0, "q": 0.70710678},
      {"type": "peaking", "frequency_hz": 220, "gain_db": 0, "q": 1},
      {"type": "peaking", "frequency_hz": 550, "gain_db": 0, "q": 1},
      {"type": "peaking", "frequency_hz": 1500, "gain_db": 0, "q": 1},
      {"type": "peaking", "frequency_hz": 3500, "gain_db": 0, "q": 1},
      {"type": "high_shelf", "frequency_hz": 10000, "gain_db": 0, "q": 0.70710678}
    ]
  },
  "dynamic_eq": {
    "enabled": false, "frequency_hz": 3500, "q": 1.4, "threshold_dbfs": -24,
    "ratio": 2, "max_reduction_db": 6, "attack_ms": 8, "release_ms": 100
  },
  "deesser": {
    "enabled": false,
    "stages": [
      {"band_low_hz": 4000, "band_high_hz": 6000, "threshold_dbfs": -24, "ratio": 3, "max_reduction_db": 6, "attack_ms": 2, "release_ms": 60},
      {"band_low_hz": 8000, "band_high_hz": 11000, "threshold_dbfs": -27, "ratio": 3, "max_reduction_db": 6, "attack_ms": 2, "release_ms": 60}
    ]
  },
  "multiband_compressor": {
    "enabled": false, "crossover_hz": [220, 3500],
    "bands": [
      {"threshold_dbfs": -24, "ratio": 2, "knee_db": 6, "attack_ms": 30, "release_ms": 160, "makeup_db": 0},
      {"threshold_dbfs": -24, "ratio": 2, "knee_db": 6, "attack_ms": 15, "release_ms": 120, "makeup_db": 0},
      {"threshold_dbfs": -24, "ratio": 2, "knee_db": 6, "attack_ms": 5, "release_ms": 80, "makeup_db": 0}
    ]
  },
  "saturation": {
    "enabled": false, "mode": "soft_clip", "model_id": null, "drive_db": 0, "wet": 1
  },
  "opto_compressor": {
    "enabled": false, "threshold_dbfs": -20, "ratio": 2, "knee_db": 6,
    "attack_ms": 15, "release_ms": 120, "slow_release_ms": 700, "makeup_db": 0
  },
  "transient_shaper": {
    "enabled": false, "attack_db": 0, "sustain_db": 0, "attack_ms": 10, "release_ms": 120
  },
  "ms_imager": {"enabled": false, "width": 1, "side_hpf_hz": 220},
  "reverb": {"enabled": false, "pre_delay_ms": 20, "decay_s": 1.2, "damping_hz": 6500, "wet": 0.12},
  "delay": {"enabled": false, "time_ms": 250, "feedback": 0.2, "low_cut_hz": 150, "high_cut_hz": 6500, "wet": 0.1},
  "target_lufs": -16
}
```

Сигнальный порядок совпадает с примером, за исключением `output_gain_db`, который применяется после `delay`. `enabled: false` означает сквозной сигнал для секции. Оба канала динамических секций используют общий gain reduction по максимуму амплитуд детектора по каналам. `wet` — линейная доля обработанного сигнала от `0` до `1`, с выравниванием задержки dry и wet.

| Секция | Семантика и ограничения v1 |
| --- | --- |
| `eq` | Ровно шесть параметрических полос в порядке обработки. Первая `low_shelf`, следующие четыре `peaking`, последняя `high_shelf`. `frequency_hz` от 20 до 20 000, `gain_db` от −24 до +24, `q` от 0.1 до 18. |
| `dynamic_eq` | Peaking cut с фиксированным `frequency_hz: 3500` и настраиваемым `q`. Детектор слышит эту полосу. `max_reduction_db` — неотрицательный предел среза от 0 до 24. |
| `deesser` | Два последовательных split-band деэссера. Границы `4000, 6000` и `8000, 11000` фиксированы. Компрессируется только выделенная полоса. `max_reduction_db` применяется в каждой ступени. |
| `multiband_compressor` | Две строго возрастающие частоты `crossover_hz`, три набора параметров в порядке low/mid/high. Linkwitz–Riley 4-го порядка на каждой частоте, по две секции Butterworth 2-го порядка. При суммировании компенсируется фаза ветви, которую не делили вторым кроссовером. |
| `saturation` | `mode` равен `soft_clip`, `nam_a2` или `rtneural_s4d`. Для `soft_clip` `model_id` равен `null`. Для двух модельных режимов `model_id` — ключ одной зарегистрированной RT-модели из `AppGroup/vocal_models/<model_id>/`. Загрузка и проверка формата идут на control queue. `drive_db` от 0 до 24. |
| `opto_compressor` | Оптическая компрессия с двумя временами восстановления. `slow_release_ms` от `release_ms` до 5000. |
| `transient_shaper` | `attack_db` и `sustain_db` от −12 до +12 усиливают или ослабляют атаку и сустейн. `attack_ms` и `release_ms` задают времена детектора. |
| `ms_imager` | В стерео `M = (L + R)/2`, `S = (L - R)/2`. К `S` применяется HPF Butterworth 2-го порядка на фиксированных 220 Hz, затем `width` от 0 до 2. Выход `L = M + S`, `R = M - S`. Моно проходит сквозным сигналом. |
| `reverb` | `pre_delay_ms` от 0 до 250, `decay_s` — RT60 от 0.1 до 12, `damping_hz` — частота ВЧ-демпфирования от 20 до 20 000. |
| `delay` | `time_ms` от 1 до 2000, `feedback` от 0 до 0.95, фильтры петли `low_cut_hz < high_cut_hz` в пределах 20–20 000 Hz. |
| `target_lufs` | Целевая integrated loudness по ITU-R BS.1770-4, от −70 до 0 LUFS. Matcher проверяет её на эталонном рендере. В AU уровень задают явные `input_gain_db` и `output_gain_db`. |

Общие диапазоны — `threshold_dbfs` от −80 до 0, `ratio` от 1 до 20, `knee_db` от 0 до 24, `attack_ms` от 0.1 до 1000, `release_ms` от 1 до 5000, `makeup_db`, `input_gain_db` и `output_gain_db` от −24 до +24. Все частоты должны быть ниже Nyquist выбранной частоты дискретизации. Для `crossover_hz` применяется диапазон 20–20 000 Hz.

T3.1 владеет эталонным C++20/vDSP в `Packages/StudioDSPCore`. Для RT-слота T3.1 реализует или закрепляет расширение S4D для RTNeural и проверяет его на экспортированном checkpoint. У каждой модели есть `manifest.json` с полями `id`, `mode`, `sample_rate_hz`, `artifact` (имя файла), `sha256`, `license` и `license_tier`. Тот же пакет доступен для офлайн-рендера в `$STUDIOHUB_SSD_ROOT/models/vocal_strip_rt/<model_id>/`. Загрузка активного модельного слота требует совместимых весов и частоты. [Формат NAM](https://github.com/sdatkinson/NeuralAmpModelerCore), [Слои RTNeural](https://github.com/jatinchowdhury18/RTNeural).

Для T3.3 и T3.5 T3.1 предоставляет офлайн-запуск общей DSP-цепи через `$STUDIOHUB_SSD_ROOT/bin/studio-preset-render-cli --input <wav> --preset <json> --output <wav>`. У WAV те же частота и каналы, что у входа, формат IEEE float32. Задержка компенсируется, файл содержит ровно число входных кадров плюс `ceil(tail_seconds * sr)` кадров хвоста. Все три аргумента обязательны. Коды выхода и правила атомарной записи совпадают со `studio-stretch-cli` из §3. Модельный слот разрешается через `models/vocal_strip_rt/` и проверяется Worker перед запуском.

T3.5 подгоняет параметры через DiffVox, `dasp-pytorch` и ST-ITO, проецирует их на поля и диапазоны v1 и проверяет итог на эталонном рендере. Сравнение уровней, integrated LUFS и суббаса в полосе 20–120 Hz проводится по выровненным входным кадрам. Worker публикует JSON на SSD, `StudioMLBridge` валидирует его и атомарно переносит в соответствующую область App Group. AU декодирует и подготавливает коэффициенты на control queue, атомарно переключает готовое состояние на границе блока и сохраняет последний валидный пресет при ошибке.

## 3. `studio-stretch-cli` и WarpMap

T3.1 владеет C++-обёрткой Signalsmith Stretch и CLI. T3.3, T3.4 и T3.7 используют приведённый интерфейс для офлайн-обработки. Живой AU и редактор используют тот же нативный DSP для операций внутри процесса. CLI устанавливается как `$STUDIOHUB_SSD_ROOT/bin/studio-stretch-cli`. [Signalsmith Stretch C++ API](https://github.com/Signalsmith-Audio/signalsmith-stretch).

| Флаг | Контракт |
| --- | --- |
| `--input <wav>` | Обязательный путь к непустому WAV, mono или stereo, PCM integer или IEEE float32. |
| `--output <wav>` | Обязательный путь вывода. IEEE float32 WAV с частотой и числом каналов входа. Для существующего файла возвращается ошибка. Валидный файл публикуется атомарно. |
| `--warp-map <json>` | Путь к файлу UTF-8 JSON с `WarpMap`. При отсутствии применяется тождественная карта на весь вход. |
| `--pitch-semitones <number>` | Конечное число полутонов, `0` по умолчанию. Константа на вызов, положительное значение повышает тон. |
| `--formant-factor <number>` | Конечный множитель больше нуля, `1` по умолчанию. Применяется с компенсацией изменения формант от pitch shift. |
| `--vocal-mode` | Булев флаг без значения. Включает окно `round(0.05 * sr)` и шаг `round(0.015 * sr)` с округлением половин вверх. Иначе используется Signalsmith `presetDefault`. |
| `--tonality-limit <hz>` | Частота в Hz в диапазоне `0 <= hz <= sr/2`. По умолчанию `0`, отключение лимита. В `setTransposeSemitones` передаётся `hz / sr`. |

Пригодный для вызова канонический `WarpMap` для исходника длиной 3 с.

```json
[
  {"src_sec": 0.0, "dst_sec": 0.0, "kind": "consonant"},
  {"src_sec": 0.09, "dst_sec": 0.09, "kind": "vowel"},
  {"src_sec": 2.70, "dst_sec": 2.55, "kind": "breath"},
  {"src_sec": 3.0, "dst_sec": 2.85, "kind": "breath"}
]
```

- Корень — массив из двух и более якорей. У якоря ровно три поля. `src_sec` и `dst_sec` — конечные неотрицательные секунды на шкалах исходного и результирующего клипов. `kind` — одно из `vowel`, `consonant`, `breath` и описывает интервал до следующего якоря. Замыкающий якорь повторяет последний `kind`.
- Обе координаты строго возрастают до и после пересчёта в сэмплы через `round(sec * sr)` с округлением половин вверх. `src_sec` ограничен длиной входа. Первый исходный якорь допускает срез начала, последний — срез конца. Ненулевой первый `dst_sec` задаёт ведущую тишину. Линейная интерполяция между якорями задаёт отображение времени. `kind` передаёт разметку для выбора якорей в вызывающем модуле.
- Офлайн-путь сохраняет непрерывное состояние между интервалами, компенсирует входную и выходную задержки Signalsmith и возвращает ровно `round(last.dst_sec * sr)` кадров. Карта и её длина одинаково интерпретируются в CLI и нативной обёртке. Живой AU отдаёт ровно запрошенное число кадров, изменение длины через WarpMap выполняется офлайн.
- Код выхода `0` означает готовый файл, `2` — невалидные флаги, входные данные или карта, `1` — ошибка I/O или DSP. CLI оставляет `stdout` пустым и пишет диагностику в `stderr`.

Для T3.7 общая нативная обёртка также принимает траекторию сдвига высоты. Файл `options.pitch_curve` содержит массив `[{"src_sec":0.0,"semitones":0.0},{"src_sec":0.48,"semitones":-0.5}]`. Время начинается с нуля, строго возрастает и ограничено длиной входа. Значения конечны, между точками линейная интерполяция, после последней точки сохраняется её значение. Шкала `src_sec` соответствует исходному аудио до WarpMap и компенсации задержки. CLI сохраняет скалярный `--pitch-semitones`, а переменная траектория передаётся нативному DSP редактором и HQ Neural Bounce.

## 4. Python Worker и `audio_cpp_bridge`

### Внешний SSD

| Путь относительно `STUDIOHUB_SSD_ROOT` | Назначение |
| --- | --- |
| `.venv/`, `python/`, `python-bin/`, `.cache/` | Среда Python 3.12, бинарники и кэши из `Scripts/ssd_env.sh`, включая `.cache/uv`, `.cache/huggingface` и `.cache/torch`. |
| `models/custom/` | Существующий каталог drop-in моделей для Worker. |
| `models/rvc_voices/<voice_id>/` | Веса RVC-MLX, конфигурация голоса и `manifest.json` с данными лицензии и SHA-256. |
| `models/gguf/<model_id>/` | GGUF, конфигурация и вспомогательные файлы выбранного семейства `audio.cpp`. |
| `models/vocal_strip_rt/<model_id>/` | Пакеты моделей NAM A2 или RTNeural S4D для офлайн-рендера. |
| `bin/audio-cli` | Путь StudioHub к закреплённому `audiocpp_cli` для arm64 с Metal. Установка принадлежит T3.6. |
| `bin/studio-stretch-cli` | CLI Signalsmith из T3.1. |
| `bin/studio-preset-render-cli` | Эталонный офлайн-рендер пресетов из T3.1. |
| `tmp/studiohub-model.lock` | Общая блокировка модельной стадии для процессов на этом SSD. |
| `tmp/v3/<job_uuid>/` | Рабочий каталог задачи с отдельными подкаталогами стадий, включая изоляцию `all-in-one-mlx`. |
| `outputs/v3/<job_uuid>/` | Опубликованные результаты. `job_uuid` генерирует Worker независимо от клиентского `id`. |

Пути моделей, временных файлов и артефактов проверяются после разрешения симлинков и остаются на том же внешнем томе. Python, `uv`, Hugging Face, MLX, Demucs и модели `all-in-one-mlx` используют пути SSD из AGENTS. Подготовленные файлы публикуются атомарным переносом внутри тома после успешной валидации результатов. При ошибке, отмене или отключении SSD частичный результат не публикуется.

### NDJSON

Точка входа — `Scripts/run_worker.sh` и `Worker/studio_worker/worker.py`. Один JSON-объект UTF-8 на строку `stdin` и `stdout`. Worker пишет в `stdout` только события, включая сообщения о сбое. Логи Python, нативных библиотек и внешних CLI идут в `stderr`. `inspect` и существующий режим разделения сохраняют контракты, описанные в [Worker/README.md](Worker/README.md).

Запрос Release 3 задаёт `action: "v3"`, непустой строковый `id` (уникальный среди активных запросов), `module`, абсолютный путь исходника `input`, объект `options` и необязательный boolean `commercial_safe_only`, по умолчанию `false`. `StudioMLBridge` передаёт один запрос новому процессу и закрывает stdin. Пути в `options` — абсолютные строки. Поля с указанным значением по умолчанию можно опустить.

| `module` | `options` |
| --- | --- |
| `vocal_rescue` | `mode` — `suno`, `dirty_vocal` или `dry_rap`, по умолчанию `dirty_vocal`. `input_sr` задаёт De-Sand 12 кГц (24000) или 8 кГц (16000). Для `dry_rap` укажите `content` со значением `dry_rap` или `speech`. |
| `voice_lab` | `model_id` — ключ модели. RVC-MLX принимает `voice_id` или путь `checkpoint` из SSD-манифеста. Другие конвертеры принимают `reference` (WAV). `choir_preset` — ID из §7, отсутствие означает одиночный голос. Для хора доступны `voices`, `layer_count`, `key` и `export_individual_dry`. `f0_backend` — `swiftf0` (по умолчанию для Python) или `rmvpe`. Опциональный `few_shot_inputs` — массив WAV-путей для адаптации Seed-VC. Опциональный `post_preset` — JSON для обработки `voice_mix`. |
| `auto_aligner` | `reference` — лид, `input` — первый дубль, `backings` — остальные WAV в порядке экспорта. `mode` принимает `auto`, `textless`, `singing` или `ctc`. Для `singing` и `ctc` задайте общий `transcript` и язык `language`. Дополнительные настройки включают `tightness` (0–100), `protect_breaths` и `protect_consonants`. |
| `mix_matcher` | `reference` — WAV, `scope` — `vocal` или `mix`. Опциональный `target_lufs` переопределяет измеренную громкость референса. `preview` запрашивает WAV эталонного рендера. |
| `creative_ai` | `operation` — `vocal_to_bgm` или `sam_audio`. `prompt` — строка стиля для Vocal-to-BGM или текстовый запрос разделения для SAM-Audio. |
| `pitch_editor` | `pitch_curve` — путь к JSON траектории из §3. `modified_f0` — путь к JSON с параллельными массивами `timestamps`, `pitch_hz` и `confidence` из редактора. Для ранних запросов Worker ищет `modified-f0.json` рядом с траекторией. `warp_map` — опциональный путь к WarpMap. |

Worker также принимает имена `suno_rescue` и `vocal_align` для `vocal_rescue` и `auto_aligner` соответственно. В событиях и именах стадий сохраняется имя из запроса.

```json
{"id":"v3-42","action":"v3","module":"mix_matcher","input":"/Volumes/Studio/StudioHub/verse.wav","options":{"reference":"/Volumes/Studio/StudioHub/reference.wav","scope":"vocal"},"commercial_safe_only":false}
```

Каждое событие принятого V3-запроса содержит `id`, `action: "v3"`, `module` и `event`. У ошибок разбора строки, из которой нельзя извлечь `id`, используется существующий вариант `id: null`. Роутер Swift декодирует события V3 по `action` до разбора результата разделения.

| `event` | Поля поверх конверта |
| --- | --- |
| `progress` | `stage` — стабильное имя `<module>.<stage>`, `progress` — монотонная доля всей задачи в `[0, 1)`. Необязательные `effect`, `model`, `model_name`, `completed_models`, `total_models`, `completed_chunks`, `total_chunks`, `eta_sec` следуют ключам существующего Worker. Отсчёт `completed_*` начинается с 0. |
| `download_progress` | `model_id`, `model_name`, `downloaded_bytes`, `total_bytes`, `speed_bps`, `eta_sec`. Неизвестные `total_bytes` и `eta_sec` равны `null`. |
| `warning` / `error` | Стабильный строковый `code` и человекочитаемый `message`. `error` завершает задачу. |
| `result` | `progress: 1.0`, `output_dir` и `artifacts`, массив объектов с обязательными `role`, абсолютным `path` и `media_type` (`audio/wav` либо `application/json`). В массиве только опубликованные файлы. |

```ndjson
{"id":"v3-42","action":"v3","module":"mix_matcher","event":"progress","stage":"mix_matcher.fit","progress":0.42,"completed_chunks":3,"total_chunks":8,"eta_sec":18}
{"id":"v3-42","action":"v3","module":"mix_matcher","event":"result","progress":1.0,"output_dir":"/Volumes/Studio/StudioHub/outputs/v3/80dc2f88-5403-4f19-872c-fec28052dd05","artifacts":[{"role":"preset","path":"/Volumes/Studio/StudioHub/outputs/v3/80dc2f88-5403-4f19-872c-fec28052dd05/reference-fit.json","media_type":"application/json"}]}
```

Ровно одно терминальное событие на принятый `id`. Основные коды ошибок — `invalid_request`, `invalid_preset`, `invalid_warp_map`, `license_tier_blocked`, `unsupported_backend`, `memory_budget_exceeded`, `ssd_unavailable`, `cancelled`, `stage_failed`. Если `SIGTERM` или потеря SSD оборвали соединение до терминального события, `StudioMLBridge` завершает запрос локальной ошибкой или отменой. Действующие запросы отделения стемов остаются на своих 44.1 kHz. Публикуемые WAV в V3 — 48 kHz IEEE float32, с сохранением mono/stereo согласно типу артефакта.

### API модулей

Пакет `Worker/studio_worker/release3/` содержит по модулю на указанное ниже имя, общие типы в `contracts.py` и адаптер в `audio_cpp_bridge.py`. T3.8 владеет общими типами и запуском стадий. Их интерфейс из этого раздела доступен отдельным worktree до финальной интеграции.

```python
def run(request: V3Request, ctx: V3JobContext) -> list[V3Artifact]: ...

def audio_cpp_bridge(
    ctx: V3JobContext,
    *,
    operation: str,
    model_id: str,
    input_path: Path,
    output_path: Path,
) -> Path: ...
```

`V3Request` содержит поля запроса из NDJSON. `V3JobContext` передаёт `ssd_root: Path`, `work_dir: Path`, `emit(event: dict) -> None` и `check_cancelled() -> None`. `emit` принимает поля события без `id`, `action` и `module`, которые добавляет Worker. Модули сообщают прогресс и предупреждения, возвращают `V3Artifact(role: str, path: Path, media_type: str)` с путями внутри `work_dir` или поднимают ошибку с кодом. Worker владеет шлюзом памяти, публикацией, терминальным событием и отменой дочерних процессов.

Каждая модельная стадия, включая модельный слот офлайн-постобработки, выполняется через `ctx.run_stage(stage: str, model_id: str, profile_id: str, body: Callable[[], T]) -> T`. `profile_id` выбирает зарегистрированный профиль из §1. Worker проверяет лицензию, SSD и лимит до вызова `body`. `body` синхронно проводит стадию и ждёт освобождения модели. Worker и его дочерние процессы, владеющие весами, удерживают `flock(LOCK_EX)` на `tmp/studiohub-model.lock` до выхода стадии. Для subprocess дескриптор блокировки живёт до выхода model-owning процесса. Процессы остаются в группе Worker для паузы и отмены. Загрузка весов начинается внутри `body`. Лицензионный фильтр из запроса применяется и при выборе fallback.

`audio_cpp_bridge` запускает `$STUDIOHUB_SSD_ROOT/bin/audio-cli` отдельной стадией и возвращает проверенный `output_path` внутри `work_dir`. Для профиля single-output WAV базовые аргументы закреплённого upstream — `--task <task> --family <family> --model <dir> --backend metal --audio <input> --out <output> --out-format float32`. `operation` и `model_id` разрешаются по каталогу в проверенный профиль с `task`, `family` и папкой модели. Адаптер пользуется списком аргументов процесса, передаёт отмену и отделяет логи CLI от NDJSON. Неподдерживаемая комбинация возвращает ошибку `unsupported_backend`, после которой оркестратор может выбрать следующий допущенный рантайм. T3.6 фиксирует ревизию CLI, сверяет `--help` и `--list-loaders` и проверяет каждый заявленный профиль на M1 Pro. [Документация `audiocpp_cli`](https://github.com/0xShug0/audio.cpp/blob/main/docs/usage.md).

| Задача | `module` | Основные `role` в результате |
| --- | --- | --- |
| T3.2 | `vocal_rescue` | `rescued_vocal` |
| T3.3 | `voice_lab` | `voice_mix`, `dry_voice` для каждого отдельно экспортируемого голоса |
| T3.4 | `auto_aligner` | `aligned_vocal`, `warp_map` |
| T3.5 | `mix_matcher` | `preset`, `fit_report` с измерениями и 46 контролами для микса, опционально `mix_preview` |
| T3.6 | `creative_ai` | `background_music` для Vocal-to-BGM или `separated_audio` для SAM-Audio |
| T3.7 | `pitch_editor` | `pitch_bounce` для HQ Neural Bounce |

## 5. AUv3 App Sandbox и RT IPC

- Host и `StudioHubVocalStripAU` используют App Group `$(TeamIdentifierPrefix)com.studiohub.shared`, раскрытый при сборке в `StudioHubAppGroupID` в `Info.plist`. Host подписывается Personal Team, расширение подписывается той же командой и включает App Sandbox. Пресеты и проверенные малые RT-модели живут в контейнере группы. Воркер и тяжёлые веса остаются на SSD под управлением host.
- Полное имя POSIX shm содержит **не более 31 ASCII-байта** и формируется без ведущего `/`. Обычный 10-символьный Team ID вместе с `.com.studiohub.shared` занимает все 31 байт. Apple требует для открытия из App Sandbox имя вида `<group identifier>/<unique name>`, которому здесь потребовалось бы больше 31 байта. Поэтому host создаёт POSIX shm через `shm_open` с `O_CREAT | O_EXCL | O_RDWR`, правами `0600` и именем `shv3.<uuid_base32>` (26 символов RFC 4648 в нижнем регистре без padding), затем снимает имя через `shm_unlink`. AU получает открытый FD по `SCM_RIGHTS` через сокет `AF_UNIX` `SOCK_STREAM` по пути `AppGroup/shv3.sock` и вызывает `mmap(MAP_SHARED)` на control queue. [Apple App Groups IPC](https://developer.apple.com/documentation/bundleresources/entitlements/com.apple.security.application-groups), [Darwin `PSHMNAMLEN`](https://github.com/apple-oss-distributions/xnu/blob/main/bsd/sys/posix_shm.h).
- AU отправляет байт `0x01` для POSIX shm. Host создаёт новый сегмент, инициализирует его и отвечает тем же байтом с одним FD. Sandbox отдельно проверяет `mmap` POSIX shm. При `EACCES` или `EPERM` AU переподключается с байтом `0x02`. Host отвечает `0x02` и выдаёт FD на файл `AppGroup/ipc/v3/<uuid>.shm` с правами `0600` и тем же ABI. Файл живёт до закрытия соединения. T3.1 проверяет оба пути в подписанной паре до интеграции T3.8. Передача POSIX shm и ABI проверены на macOS 26.7.3 между двумя процессами без App Sandbox. [Darwin `pshm_mmap`](https://github.com/apple-oss-distributions/xnu/blob/main/bsd/kern/posix_shm.c#L769-L775).
- ABI v1 занимает 64 байта little-endian. Смещение `0` — ASCII `SHV3`, `4` — `uint32` версии (`1`), `8` — `uint32` размера (`64`), `12` — четыре нулевых байта, `16` — выровненный lock-free `uint64` snapshot, `24..63` — зарезервированные нули. Snapshot содержит IEEE float32 peak-амплитуды последнего блока, вход в младших 32 битах, выход в старших. AU публикует одной атомарной записью, host считывает одной атомарной загрузкой. Обе стороны держат сокет до конца подключения. При обрыве AU временно использует локальные метры и переподключается на control queue. После замены RT-указателя старая область снимается только после завершения всех блоков, которые могли её использовать. Создание, подключение, валидация, `mmap`, снятие отображения и закрытие FD выполняются вне RT.
- При наличии вспомогательных RT-потоков AU получает `osWorkgroup` хоста через `renderContextObserver`. Каждый вспомогательный поток присоединяется к нему сам через `os_workgroup_join` и покидает его через `os_workgroup_leave` при смене контекста или остановке. При nil-контексте или сбое присоединения работает однопоточный DSP. `internalRenderBlock` и RT-наблюдатель обходятся без аллокаций, блокировок, ARC, файлового I/O и логов. Тяжёлые стадии и CLI доступны только вне RT. AU сообщает точные latency и tail time и поддерживает вызовы на main thread в `auval`. [Apple Audio Unit workgroups](https://developer.apple.com/documentation/audiotoolbox/adding-audio-unit-auxiliary-real-time-threads-to-audio-workgroups).

## 6. Лицензионная матрица и режимы

Каждая запись модели в `Worker/presets/models_*.json` содержит строковые `license` и `license_tier`. `license` — точный SPDX-идентификатор или выражение для применимых лицензий, с `LicenseRef-Unpublished` для артефакта без опубликованных условий. В манифесте закрепляются версия/SHA-256 и источник лицензии для каждого артефакта. Проверяются код, веса, конвертированные веса, вспомогательные модели и голосовой checkpoint. Для связки берётся самый строгий применимый tier. [SPDX License List](https://spdx.org/licenses/).

| Лицензия | `license_tier` |
| --- | --- |
| `MIT`, `Apache-2.0`, `0BSD`, `BSD-2-Clause`, `BSD-3-Clause`, `CC-BY-4.0` | `commercial_safe` при подтверждении условий для всех частей и выполнении требований к атрибуции и notices. |
| `CC-BY-NC-4.0`, `CC-BY-NC-SA-4.0`, `GPL-3.0-only`, `GPL-3.0-or-later`, `AGPL-3.0-*`, `LicenseRef-Unpublished` и лицензии за пределами allowlist | `personal_research_only`. В частности, так маркируются сборки или голоса `RVC-MLX`, для которых условия не опубликованы. |

Это консервативный продуктовый фильтр. GPL допускает коммерческое использование с выполнением условий лицензии, а StudioHub относит его к `personal_research_only` в Release 3. GPL/AGPL-зависимости остаются в SSD Worker согласно AGENTS. Для модели без опубликованных условий запись доступна для локально предоставленного артефакта при наличии разрешения владельца прав. [GNU GPL v3](https://www.gnu.org/licenses/gpl-3.0.html).

- **Max Quality (Personal/Camp)** — режим по умолчанию, `commercial_safe_only: false`. В каталоге доступны оба tier, включая YingMusic-SVC, Seed-VC, SoulX-Singer-SVC, RVC-MLX, UniverSR и Apollo Vocal. Для примера, опубликованные веса Seed-VC отмечены GPL-3.0, а Vocal checkpoint Apollo от baicai1145 — CC-BY-NC-SA-4.0. Лицензия репозитория сама по себе не определяет лицензию конкретного checkpoint. [Веса Seed-VC](https://huggingface.co/Plachta/Seed-VC), [Apollo Vocal](https://huggingface.co/baicai1145/Apollo-vocal-msst).
- `commercial_safe_only: true` немедленно фильтрует каталог, выбор пресетов и автоматические fallback-кандидаты. Worker повторно проверяет выбранные модели перед загрузкой и каждой стадией, включая уже скачанные и пользовательские веса. Заблокированный профиль возвращает `license_tier_blocked` до загрузки весов. `StudioMLBridge` применяет новое значение ко всем ожидающим отправки задачам. Запущенная задача выполняется с флагом из своего запроса.
- T3.8 добавляет генерацию `THIRD_PARTY_NOTICES.md` для будущего релиза из закреплённых лицензий фактически поставляемых компонентов и предлагаемых моделей. Вывод стабильно сортируется по компоненту и артефакту и включает имя, версию, правообладателя, лицензию, ссылки на лицензию и источник, а также обязательные тексты notices и атрибуцию.

## 7. Передача результатов между worktree и приёмка

| Worktree | Что передаёт другим задачам |
| --- | --- |
| T3.1 · Чат 1 | `StudioHubVocalStripAU`, эталонный DSP и `studio-stretch-cli`. Чаты 3/4/7 проверяют общий WarpMap. Чаты 3/5 используют офлайн-рендер DSP, Чат 5 проверяет загрузку пресета в AU. |
| T3.2 · Чат 2 | `vocal_rescue` и очищенный 48 kHz вокал как вход Voice Lab, Aligner или Matcher. T3.2 выбирает последовательность MVSep Karaoke/DeReverb/DeEffect, Apollo Vocal и UniverSR 48k, с MossFormer2 и LavaSR v2 для сухого рэпа. |
| T3.3 · Чат 3 | `voice_lab` с YingMusic-SVC, SoulX-Singer + UniverSR, RVC-MLX 48k RefineGAN/TITAN + ContentVec/SPIN, Seed-VC few-shot, SwiftF0/RMVPE + Sweetspot, офлайн пост-DSP и четырьмя пресетами хора. |
| T3.4 · Чат 4 | `auto_aligner` с SSL-Pyramid DTW, HubertFA ONNX для EN и уточнения вдохов, `ctc-forced-aligner` MMS-300M для RU/EN. Публикует WarpMap и рендер CLI для сверки якорей. |
| T3.5 · Чат 5 | `mix_matcher` и пресет v1 для AU, с проверкой эталонного рендера и защиты суббаса. |
| T3.6 · Чат 6 | `creative_ai` с ACE-Step 1.5 Vocal-to-BGM и SAM-Audio MLX. `Scripts/setup_audio_cpp.sh` готовит `bin/audio-cli` и проверяет Metal, команда адаптера общая для остальных задач. |
| T3.7 · Чат 7 | `Packages/StudioPitchEditor/` на SwiftF0 и Signalsmith с HQ Neural Bounce. В нативном и офлайн-путях соблюдается единый контракт времени. |
| T3.8 · Интеграция | Роутер `worker.py`, `StudioMLBridge`, `Scripts/setup_v3_deps.sh`, вкладка `Vocal & Mix Lab`, руководство RU и генерация notices. |

Пресеты T3.3 имеют стабильные ID `tight_doubles` (Tight Doubles), `wide_harmonies` (Wide Harmonies), `gospel_choir` (Gospel Choir) и `folk_cossack_choir` (**Folk / Cossack Choir (Казачий хор)**). Mono-safe проверяется свёрткой `(L + R) / 2` с сохранением различимости голосов. `dry_voice` — отдельные mono WAV `voice_01.wav`, `voice_02.wav` и далее на общей сетке 48 kHz, с одной нулевой точкой на шкале проекта. В сухие экспорты не впечатываются панорама, реверб, дилей и опциональный пост-DSP.

Проверки, которые закрывают T3.8.

- Общий JSON-пример v1 читается Swift и Python. Сгенерированный Matcher пресет импортируется в AU, неизвестная версия отклоняется, прежний `presets/state.json` остаётся доступен Meter AU. Рендеры сверяются по уровням, задержке, фазе кроссоверов, LUFS и суббасу.
- Один WarpMap одинаково читается Чатами 1/3/4/7. Проверяются тождественная карта, дыхание, нелинейное растяжение, неправильный порядок якорей и точное число выходных кадров при 44.1/48/96 kHz.
- Для всех V3-модулей проверяются маршрутизация, монотонный NDJSON, один терминальный результат, отказ при превышении бюджета, пауза и продолжение при записи, отмена при отключении SSD, атомарная публикация, оба режима лицензий и совместимость ранних клиентов NDJSON. На M1 Pro 16 GB фиксируются пики стадий, швы 2-секундных overlap-add, последний padded chunk и FP32-результаты MPS.
- Для AU проверяются Personal Team signing, App Group и передача FD, `auval -strict`, `pluginval` со strictness ≥ 5 и живая сессия Logic Pro 13 со сменой буфера/частоты, offline bounce и PDC. Изменения конфигурации UAD исключены инвариантами проекта.
