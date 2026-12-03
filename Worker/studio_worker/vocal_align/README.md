# Auto-Aligner T3.4

Модуль `studio_worker.vocal_align` предоставляет `run(request, ctx)` для
V3 Worker и принимает один такой же NDJSON-запрос при автономном запуске.
`input` — первый дубль, `options.backings` — дополнительные дубли в нужном
порядке, `options.reference` — лид. Каждый дубль даёт артефакты роли
`aligned_vocal` и `warp_map`. Автономный запуск публикует пакет атомарно в
`$STUDIOHUB_SSD_ROOT/outputs/v3/<uuid>/`.

```sh
export STUDIOHUB_SSD_ROOT='/Volumes/Z Slim/StudioHub'
export PYTHONPATH="$PWD/Worker${PYTHONPATH:+:$PYTHONPATH}"
"$STUDIOHUB_SSD_ROOT/.venv/bin/python" -B -m studio_worker.vocal_align <<'JSON'
{"id":"doubles","action":"v3","module":"auto_aligner","input":"/Volumes/Z Slim/StudioHub/double.wav","options":{"reference":"/Volumes/Z Slim/StudioHub/lead.wav","backings":["/Volumes/Z Slim/StudioHub/harmony.wav"],"tightness":85}}
JSON
```

| `options` | Значение |
| --- | --- |
| `mode` | `auto` по умолчанию. Без текста выбирает `textless`. С текстом выбирает `singing` для совместимого HubertFA на `en`, `zh`, `ja`, `yue`, затем `ctc`. Явные `textless`, `singing`, `ctc` выбирают соответствующий алгоритм. |
| `transcript`, `language` | Общий текст всех дублей и код ISO 639-1/639-3. При отсутствии кода символы кириллицы, каны и ханзи выбирают `ru`, `ja` или `zh`. Для латиницы используется `en`. Для кантонского укажите `yue`. |
| `feature_backend` | Для `textless` доступны `auto`, `contentvec`, `wavlm`, `mfcc`. Автовыбор пробует локальные ContentVec и WavLM, затем MFCC и chroma. |
| `tightness` | От 0 до 100. `0` сохраняет исходную временную шкалу, `100` применяет карту с заданными ограничениями. |
| `protect_breaths` | По умолчанию `true`. Вдохи сохраняют длительность. В DTW несовместимые пары пауз, вдохов и артикуляции получают повышенную стоимость. Тишина между фразами может менять длину для совмещения соседних атак. В CTC паузы также фиксируются при включённой защите. |
| `protect_consonants` | По умолчанию `true`. Согласные сохраняют длительность. CTC объединяет все символы транслитерации одной русской графемы и допускает растяжение внутри стационарной части гласной. |
| `max_stretch_ratio` | `[min, max]` с отношениями по обе стороны от `1`. По умолчанию `[0.75, 1.5]`. Скаляр `x >= 1` задаёт `[1/x, x]`. |

`WarpMap` использует секунды исходного дубля и результата. Она валидируется и
рендерится на оригинальной частоте дубля. Затем WAV для V3 пересчитывается в
48 кГц IEEE float32 с исходным числом каналов. Если лид и дубль записаны
с одинаковой длительностью, последняя точка карты сохраняет конец записи.
После пересчёта частоты Worker проверяет сэмплы и пики между ними с 4×
передискретизацией. При превышении 0 dBFS он применяет общее для каналов
усиление по всей записи, опуская максимальный пик до −0,1 дБ.
Публичную карту можно снова
передать CLI вместе с исходным дублем. Для рендера исходной частоты используется
`$STUDIOHUB_SSD_ROOT/bin/studio-stretch-cli --input … --warp-map … --output … --vocal-mode`.
Если совместимый CLI недоступен, Python применяет непрерывный фазовый вокодер
с общим фазовым поворотом для каналов. Оба пути копируют интервалы 1:1 с
короткими переходами внутри соседних изменяемых участков.

MMS сверяет фонемную карту с тембром и огибающей реальных дублей. Если карта
ухудшает акустическое совпадение, Worker уточняет её по DTW в пределах
разрешённого растяжения и защищённых фонем. Событие `unreliable_lyrics`
сообщает об уточнении или о сохранении исходного тайминга, если уточнение
также ухудшает совпадение.

## Локальные модели

MFCC/chroma и Python-рендер используют зависимости текущего Worker. Для ONNX
добавьте в SSD-окружение `onnxruntime==1.27.0`. Для CTC установите отдельно
`uroman==1.3.1.1`, `iso639-lang==2.6.3` и закреплённую сборку
`ctc-forced-aligner` с NumPy-расширением. Для чтений ханзи в `zh` и `yue`
используются `pypinyin` и `ToJyutping` соответственно. Для японского ромадзи
достаточно словаря HubertFA. Для каны доступен `uroman`, а `pyopenjtalk` и
`OPEN_JTALK_DICT_DIR` с локальным `sys.dic` на SSD дают контекстные чтения кандзи.
[ctc-forced-aligner](https://github.com/MahmoudAshraf97/ctc-forced-aligner/tree/277720ff832f6ec92bc97e32c7a6eda5dc466277) ·
[Open JTalk](https://github.com/r9y9/pyopenjtalk)

```sh
export UV_CACHE_DIR="$STUDIOHUB_SSD_ROOT/.cache/uv"
export TMPDIR="$STUDIOHUB_SSD_ROOT/tmp"
uv pip install --python "$STUDIOHUB_SSD_ROOT/.venv/bin/python" \
  onnxruntime==1.27.0 uroman==1.3.1.1 iso639-lang==2.6.3 \
  'git+https://github.com/MahmoudAshraf97/ctc-forced-aligner.git@277720ff832f6ec92bc97e32c7a6eda5dc466277'
```

В `$STUDIOHUB_SSD_ROOT/models/vocal_align/<id>/` положите односоставный
`model.onnx` и `manifest.json`. В `files` перечислите все файлы профиля и их
SHA-256. Укажите лицензию весов и сопутствующих файлов. `commercial_safe_only`
фильтрует профили по §6 `SPEC_V3.md` до загрузки весов. Модуль работает офлайн.

| ID | Экспорт и дополнительные файлы |
| --- | --- |
| `contentvec` | 16 кГц, шаг 320 сэмплов. ONNX-выход `last_hidden_state` размера `[1, T, C]`. `embedding_output` в манифесте задаёт другое имя. [ContentVec](https://github.com/auspicious3000/contentvec) |
| `wavlm` | Тот же интерфейс. Проверен `onnx/model_quantized.onnx` WavLM Base Plus ревизии `27b8ee283bf6c3a5ae77d7e90d8e40a6925288e2`. [WavLM ONNX](https://huggingface.co/Xenova/wavlm-base-plus/tree/27b8ee283bf6c3a5ae77d7e90d8e40a6925288e2/onnx) |
| `hubertfa` | Экспорт v5 со входом `waveform` на 44,1 кГц и сеткой фонем 10 мс. Нужны `VERSION`, `config.json`, `vocab.json`, словари и массив `languages` в манифесте. В публичном v0.0.7 есть EN, ZH и JA. Для YUE нужен совместимый экспорт с кантонскими фонемами и словарём. [HubertFA v0.0.7](https://github.com/wolfgitpr/HubertFA/releases/tag/v0.0.7) |
| `mms-300m` | `onnx/model_uint8.onnx` и оригинальный `vocab.json`. Веса CC-BY-NC-4.0. Шаг 20 мс. [Экспорт MMS](https://huggingface.co/onnx-community/mms-300m-1130-forced-aligner-ONNX/tree/main/onnx) · [Словарь MMS](https://huggingface.co/MahmoudAshraf/mms-300m-1130-forced-aligner/blob/main/vocab.json) |

```json
{
  "id": "mms-300m",
  "version": "uint8-dc79e3bd",
  "license": "CC-BY-NC-4.0",
  "license_tier": "personal_research_only",
  "source": "https://huggingface.co/onnx-community/mms-300m-1130-forced-aligner-ONNX",
  "files": {
    "model.onnx": "dc79e3bd48bffa9b4fb850d6195710d4eeb13e2fdf1f521eccbca512ab530254",
    "vocab.json": "6b6f1632d08b489faf2c954eb70e71f39d0861053feb9ae40da59cfa8d0ef5bb"
  }
}
```

ONNX работает по одному треку, чанками 10 секунд с перекрытием 2 секунды.
`run` делегирует модельную стадию шлюзу `ctx.run_stage`, если он доступен.
Для наследования блокировки процессом ONNX интеграционный контекст передаёт
открытый `model_lock_fd` внутри стадии. Автономный запуск держит
`tmp/studiohub-model.lock` до выхода процесса модели. Временная работа лежит
на SSD. Worker запускает сборку мусора от 7 GB суммарного физического footprint
родительского и дочернего процессов. Стадия останавливается при давлении macOS
`critical` или при суммарном footprint выше 8,5 GB в течение минимум 300 мс.

На M1 Pro 16 GB с macOS 26.7.3 и ONNX Runtime 1.27.0 измерены суммарные
пики родительского и дочернего процессов на контрольных записях.

| Профиль | Вход | Пик |
| --- | --- | ---: |
| WavLM Base Plus ONNX | 19,5 с, монодубль | 0,782 GB |
| HubertFA v0.0.7 ONNX | EN, ZH и JA, от 1 до 19,5 с | 1,146 GB |
| MMS-300M UINT8 ONNX | 19,4 с, русский монодубль | 1,079 GB |
| MFCC/chroma и Python-рендер | Два стереодубля по 89,8 с | 0,146 GB |
