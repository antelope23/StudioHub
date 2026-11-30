# Руководство StudioHub

Подберите бит в **Beat Finder**, перетащите его в Logic Pro или разберите на стемы. Во время записи держите **Metering HUD** рядом с проектом и выведите текст на iPhone. Готовый баунс можно отправить в чат кэмпа из StudioHub.

## Быстрый старт на Mac

1. Подключите **Z Slim** и откройте том в Finder. Создайте на нём папку `StudioHub`, если её ещё нет. Корень кэмпа в этом руководстве — `/Volumes/Z Slim/StudioHub`.
2. Откройте `StudioHub.app`. Если у вас только исходники, откройте `StudioHub.xcodeproj` в Xcode. В **Signing & Capabilities** выберите одну команду **Personal Team** для `StudioHub` и `StudioHubMeterAU` с включённым **Automatically manage signing**. Запустите схему `StudioHub` на **My Mac** (⌘R).
3. При запросе macOS разрешите StudioHub запись системного аудио (**System Audio Recording**). Если запрос пропустили, откройте **Системные настройки → Конфиденциальность и безопасность → Запись экрана и системного аудио** (**Screen & System Audio Recording**) и разрешите StudioHub доступ в списке записи только системного аудио. При необходимости добавьте `StudioHub.app` кнопкой «+» в этом списке. [Инструкция Apple](https://support.apple.com/guide/mac-help/control-access-screen-system-audio-recording-mchld6aa7d23/mac)
4. В окне StudioHub откройте вкладку **Settings → Storage**. Нажмите **Choose…** напротив **External SSD root** и выберите папку `StudioHub` на томе **Z Slim**. Дождитесь статуса **SSD Online**. По умолчанию библиотека использует папку `Beats` внутри этого корня.

Для анализа битов и рендера на новом SSD один раз подготовьте Python-окружение. Если `uv` или `ffprobe` ещё не установлены, на Mac с Homebrew их можно поставить командой `brew install uv ffmpeg`. [Установка uv](https://docs.astral.sh/uv/getting-started/installation/), [FFmpeg в Homebrew](https://formulae.brew.sh/formula/ffmpeg)

В Terminal из корня репозитория выполните команду с подключённым Z Slim.

```sh
STUDIOHUB_SSD_ROOT="/Volumes/Z Slim/StudioHub" Scripts/setup_ssd_env.sh
```

Скрипт разместит Python 3.12, окружение `.venv` и кэши на SSD. При первом анализе или рендере могут скачиваться веса. До прихода артистов прогоните один бит с нужными пресетом и опциями, пока у Mac есть интернет.

Автономный HTML открывается из **Help → Руководство StudioHub** (**⌘?**) или через **Open User Guide (HTML)** внизу **Settings**. [HTML-версия в репозитории](docs/StudioHub-Guide-RU.html)

## Шпаргалка

| Задача | Действие |
| --- | --- |
| Найти и быстро проверить бит | **Beat Finder** → фильтры **BPM** и **Key / Camelot** → клик по треку или **Пробел**. |
| Подготовить минус, акапеллу или стемы | **Stem Studio → Batch Queue** → пресет → сводка перед **Render**. |
| Обработать весь микс | **Restore Only** сохраняет один `restored.wav`. |
| Поймать удачный фрагмент | **⌘⇧S** сохраняет последние 60 секунд через **ShadowPlay**. |
| Отправить готовый баунс | **⌘⇧B** отправляет последний WAV из **Bounces** в чат кэмпа как M4A. |
| Дать артисту текст | **Camp Lyrics Sync → Share Teleprompter** → QR-код на iPhone. |

## Beat Finder Pro

- Ищите биты из папки `Beats` или Telegram по названию, артисту и тегам. Сузьте список через **Key / Camelot** и диапазон BPM. В **Settings → Storage → Beat analysis** можно сменить режим анализа библиотеки.
- При открытии вкладки плеер ждёт команды. Щёлкните строку бита, чтобы запустить его с начала, или нажмите **Play** для текущей позиции. Предпрослушивание доступно и во время анализа.
- Щёлкните по волне или перетащите курсор для скраббинга. На паузе меняется только позиция. Клик по цветному сегменту (**Intro**, **Verse**, **Chorus** и другие) запускает воспроизведение с его начала. Кнопка **Drop** появляется, когда известна позиция дропа.
- Слайдер громкости и кнопка **Mute** управляют уровнем предпрослушивания. **Auto-Gain** приближает его к −14 LUFS с учётом запаса до True Peak. **½×** и **×2** переключают счёт BPM в каталоге. Аудио воспроизводится с исходной скоростью.
- Потяните **Drag to Logic** в проект Logic Pro, нажмите **Send to Stem Studio** для разделения или **Send to AUv3 A/B Reference** для сравнения с миксом. StudioHub скопирует выбранный бит в App Group и рассчитает его громкость.

| Клавиша | В окне Beat Finder вне поля ввода |
| --- | --- |
| **Пробел** | Play или Pause для выбранного трека. |
| **↑** / **↓** | Выбрать предыдущий или следующий бит. |
| **←** / **→** | Перемотать на 5 секунд. |
| **D** | Начать воспроизведение с Drop, если он определён. |

## Stem Studio

1. Перетащите WAV, FLAC, MP3 или другие аудиофайлы в **Batch Queue** либо нажмите **Choose Audio…**. После проверки заголовка файла рядом с именем появится формат с частотой или битрейтом, например **WAV · 48k**, **FLAC**, **MP3 · 320k**. MP3 до 192 кбит/с выделяются оранжевым. Кнопка **×** убирает трек из очереди.
2. Выберите один **Preset** для всей очереди. Иконка **ⓘ** рядом с пресетом, **Quality** и **Apollo** открывает подсказку на русском. На переключателях подсказка появляется при наведении.
3. Выберите нужные опции и прочитайте строку прямо над **Render** или **Render Queue**. Она перечисляет фактические этапы для текущего файла, включая причину пропуска Apollo. В очереди выбранные опции общие, а решение Apollo принимается отдельно для каждого трека.
4. Прогресс показывает этап, загрузку весов, номер модели, долю чанков и оценку оставшегося времени. При активном входе записи DAW рендер ставится на паузу и продолжается после освобождения входа. **Cancel** оставляет текущий и ожидающие треки в очереди. При активном рендере связанные настройки временно показывают **Locked while Stem Studio render is running**.
5. Используйте **Audition** для проверки WAV и **Show in Finder** для переноса в Logic. Импортируйте стемы на общую начальную позицию. Папка на SSD называется `TrackName [PresetName]`. При повторном рендере к имени добавляется `(2)`, `(3)` и далее. WAV сохраняются в стерео 44,1 кГц Float.

### Матрица пресетов

| Пресет | Когда выбирать и что получите | Invert-clean и Post-FX / Phase |
| --- | --- | --- |
| **Fast Preview** | Быстро оценить материал. BS-RoFormer-SW в FP16 с двумя перекрытиями даёт шесть WAV-стемов. | DeReverb, DeNoise / DeBleed, Karaoke. |
| **Clean Instrumental** | Быстро получить `instrumental.wav`. Becruily Deux оценивает вокал для вычитания из микса. | Invert-clean, Phase Fix, DeNoise / DeBleed. |
| **Studio Instrumental** | Подготовить финальный минус. HyperACE v2 Inst, Becruily Deux и остаток SCNet XL IHF усредняются по отсчётам (`avg_wave`) в `instrumental.wav`. | Phase Fix, DeNoise / DeBleed. |
| **Clean Acapella** | Получить `vocals.wav` из ансамбля HyperACE v2 Vocals и Viperx 1297. **Also export instrumental.wav** добавляет минус. | Phase Fix, DeReverb, DeNoise / DeBleed, Karaoke. Invert-clean доступен с экспортом инструментала. |
| **Full Beat 6-Stem** | Разложить микс на `bass.wav`, `drums.wav`, `guitar.wav`, `piano.wav`, `vocals.wav` и `other.wav` через BS-RoFormer-SW. | DeReverb, DeNoise / DeBleed, Karaoke. |
| **Pro Beat + Drum Kit 10-Stem** | Свести отдельно пять музыкальных стемов и пять частей ударной установки в `drumsep/`. После ансамблей вокала и ударных работает DrumSep. **Export Drum-to-MIDI** добавляет `drumsep/drums.mid`. | Invert-clean, Phase Fix, DeReverb, DeNoise / DeBleed, Karaoke. |
| **Drum-to-MIDI Only** | Перенести ритм на свои сэмплы. Из микса выделяются ударные, затем DrumSep подготавливает `drums.mid`. Для готового стема ударных включите **Source is already drums**. | — |
| **Restore Only** | Пропустить цельный микс через Apollo, Delimit или оба. Первый экспорт сохраняется в `<TrackName> [Restore Only]/restored.wav`. | — |

**Balanced** подходит для первого рендера. Использует четыре перекрытия и FP16 на совместимых моделях. **Ultra** использует FP32 и восемь перекрытий, поэтому требует больше времени и памяти. Сравните его на финальном экспорте, если в Balanced потерялись детали. MDX23C использует FP32 в обоих режимах. **Fast Preview** использует фиксированное качество.

### Restoration & Cleanup

- **Apollo** обрабатывает артефакты сжатия с потерями. **Auto** по умолчанию запускает модель для распознанного lossy-аудио с известным битрейтом до **192 кбит/с включительно**. **On** запускает её и для lossy с более высоким или неизвестным битрейтом. **Off** отключает Apollo. Для lossless WAV и FLAC появляется **Skipped for lossless**. Если формат установить не удалось, Apollo пропускается.
- **Delimit** по умолчанию выключен. Включите для сильно лимитированного MP3, WAV или FLAC, если атаки ударных стали плоскими. В паре с Apollo работает после него.
- **Invert-clean** по умолчанию выключен. Включите при щелчках или остатках бита в оценке вокала перед фазовым вычитанием. Опция работает вне зависимости от Apollo и Delimit. Совместимые пресеты указаны в матрице.
- В **Restore Only** при выключенном Delimit и пропущенном Apollo StudioHub декодирует исходник в `restored.wav`. В сводке это **Decode only → restored.wav**. Для WAV или FLAC с пережатым мастером включите Delimit и проверьте этот этап в сводке.

### Post-FX / Phase и прослушивание

- **Phase Fix (STFT Phase Swapper)** пригодится при фазовых артефактах. Амплитуда берётся из HyperACE v2, фаза из Deux для инструментала или Viperx 1297 для вокала. Для инструментальных пресетов опция выбирает собственную цепочку.
- **DeReverb** помогает получить сухой вокал, если реверберация записана в исходнике. **DeNoise / DeBleed** пригодится при шуме или просачивании соседних дорожек. В инструментальных пресетах очищает инструментал, в вокальных работает по вокалу.
- **Karaoke Lead / Back** подойдёт для отдельного редактирования лида, бэков и адлибов. Заменяет общий вокальный WAV на `vocals_lead.wav` и `vocals_backing.wav`. Вокальные эффекты идут в порядке DeReverb → DeNoise → Karaoke.
- Когда опция несовместима с пресетом, её переключатель показывает выключенное состояние и причину блокировки. При возврате к совместимому пресету выбор восстанавливается.
- **Audition** ставит WAV на общую шкалу времени. Используйте **Track** для выбора результата из очереди, ползунок для перемотки и **Solo**, **Mute**, **Gain** на каждой дорожке. Эти регуляторы влияют на предпрослушивание. **Settings → Stem Studio → Keep intermediate stems** сохраняет `vocal_free.wav` и `drum_free.wav` из Pro Beat, а после Apollo или Delimit добавляет `restored_mix.wav` рядом со стемами.

### Drum-to-MIDI и свой DrumSep

Перетащите `drums.mid` на дорожку программного инструмента в Logic. Назначьте ударный набор и сверьте сетку с оригиналом. MIDI использует General MIDI на канале 10. Если **Drum-to-MIDI Only** не находит устойчивый темп, StudioHub сообщает об этом и записывает MIDI с темпом 120 BPM.

Чтобы использовать свою модель, положите `BS-RoFormer-DrumSep-5stem.ckpt` и её конфиг `.yaml` или `.yml` с тем же именем в `/Volumes/Z Slim/StudioHub/models/custom/`. Для конфига требуется `audio.sample_rate: 44100`. Оба пресета с DrumSep автоматически подхватят этот чекпойнт. Для MDX23C-DrumSep используется FP32. В Pro Beat его райд и крэш сводятся в один WAV `cymbals.wav`, а для MIDI анализируются отдельно.

## Metering HUD и Menu Bar

Иконка волны в строке меню macOS показывает тональность и BPM, когда они определены. По клику открывается панель с показаниями, статусом SSD, кнопками **ShadowPlay**, **Bounce to Telegram** и **Open StudioHub**.

Нажмите **Show Metering HUD**, чтобы держать плавающую панель поверх Logic. **Short-term** показывает громкость за короткий интервал, **Integrated** и **True Peak** показывают накопленную громкость и максимальный пик в dBTP с последнего сброса. Нажмите **Reset** или щёлкните по одному из этих двух чисел, чтобы начать новое измерение. По **Phase correlation** можно заметить участки, которые стоит проверить в моно. Для проверки включите воспроизведение в Logic или браузере. При сообщении **Zero stream** проверьте разрешение через **Open Privacy Settings** и нажмите **Retry Capture**. Если macOS предложит перезапуск, откройте StudioHub заново.

В меню **Key & BPM response** выберите **Fast (2s)** для быстрого переключения битов, **Studio (6s)** для обычной работы или **Locked (12s)** для более устойчивых показаний. Число показывает время, которое должен продержаться новый результат детектора. По умолчанию выбран **Studio**. Кнопка **Lock** фиксирует текущие Key и BPM до нажатия **Unlock**.

| Глобальный хоткей | Действие |
| --- | --- |
| **⌘⇧S** | **ShadowPlay** сохраняет до 60 секунд из конца текущего захвата системного аудио. Ищите `ShadowPlay-*.wav` в корне `/Volumes/Z Slim/StudioHub`. Нажмите сочетание сразу после фристайла или удачного фрагмента. |
| **⌘⇧B** | **Bounce to Telegram** отправляет M4A-версию последнего готового WAV из папки **Bounces** в настроенный чат. Перед нажатием проверьте имя файла в **Camp Tools**. |

Сочетания работают при запущенном StudioHub, в том числе когда активен Logic. Те же действия доступны из строки меню.

## Camp Tools

### Telegram-канал и чат кэмпа

1. Откройте **@BotFather** в Telegram, отправьте `/newbot`, укажите имя и username бота. Сохраните выданный токен через поле **Bot token** в StudioHub на шаге 5. Токен хранится в Связке ключей macOS. [Создание бота у Telegram](https://core.telegram.org/bots/features#creating-a-new-bot)
2. Откройте закрытый канал с битами и добавьте бота через список администраторов канала, чтобы он получал новые посты.
3. Добавьте того же бота участником группы кэмпа. Проверьте, что в группе ему разрешено отправлять аудио.
4. В Telegram Desktop скопируйте ссылку на сообщение в закрытом канале через **Copy Message Link**. Для ссылки вида `https://t.me/c/1234567890/42` возьмите ID `1234567890`, прибавьте `1000000000000` и поставьте минус. Получится `-1001234567890`. Для закрытой супергруппы кэмпа используйте число из её ссылки по той же формуле. Для публичной супергруппы в **Camp chat ID** можно указать её `@username`. Если ссылку с числом получить не удаётся, воспользуйтесь Bot API ниже. [Формат ссылок Telegram](https://core.telegram.org/api/links#message-links), [числовые ID Bot API](https://core.telegram.org/api/bots/ids)
5. В **Settings → Telegram** заполните **Beats channel chat ID**, **Camp chat ID** и **Bot token**. Нажмите **Save Telegram Settings**. При последующем изменении ID оставляйте поле токена пустым, чтобы использовать сохранённый токен.
6. В **Beat Finder** дождитесь **Listening for channel posts** и опубликуйте новый `.mp3` размером до 20 МБ в канале как аудио или файл. Проверьте, что он появился в библиотеке. Старые биты, WAV и крупные файлы скачивайте через Telegram Desktop в папку, выбранную в **Telegram Downloads**. StudioHub импортирует их в библиотеку на SSD. При ошибке `409` проверьте, что токен используется только одним экземпляром StudioHub и для этого бота не настроен webhook. [Получение обновлений Bot API](https://core.telegram.org/bots/api#getupdates)

<details>
<summary>Как узнать числовой ID через Bot API</summary>

До включения синхронизации опубликуйте свежий пост в канале или отправьте в группе `/start@имя_бота`, подставив username своего бота. Затем вставьте команду в Terminal. Ввод токена скрыт, команда выводит только ID и названия полученных каналов и групп. Если нужный чат не появился, отправьте ещё один пост или команду после первого запроса и повторите. При уже запущенной синхронизации сначала выйдите из StudioHub.

```sh
"/Volumes/Z Slim/StudioHub/.venv/bin/python" - <<'PY'
import json
from getpass import getpass
from urllib.parse import urlencode
from urllib.request import urlopen

token = getpass("Токен бота: ").strip()
data = urlencode({"allowed_updates": json.dumps(["channel_post", "message"])}).encode()
try:
    with urlopen(f"https://api.telegram.org/bot{token}/getUpdates", data=data, timeout=15) as response:
        updates = json.load(response)["result"]
except (OSError, ValueError, KeyError):
    raise SystemExit("Проверьте токен, интернет и другие подключения к боту.") from None

chats = {}
for update in updates:
    message = update.get("channel_post") or update.get("message")
    if message and message["chat"]["type"] in {"channel", "group", "supergroup"}:
        chat = message["chat"]
        chats[chat["id"]] = chat["title"]
for chat_id, title in chats.items():
    print(chat_id, title)
PY
```

</details>

### Camp Bounce Bot

1. В **Camp Tools → Camp Bounce Bot** нажмите **Choose Bounces…** и выберите папку, в которую Logic будет писать WAV.
2. Сделайте bounce в формате WAV в выбранную папку. Когда Logic допишет файл, его имя появится вместо **Waiting for a finished WAV bounce**.
3. Если к версии нужна пометка, впишите её в **Optional note**. Нажмите **Send Latest Bounce** или **⌘⇧B**. В чате появится аудио в M4A с подписью, включающей доступные BPM, тональность и интегральную громкость из исходного WAV.

### Camp Lyrics Sync на iPhone

1. Подключите Mac и iPhone к одной сети Wi‑Fi. В **Camp Tools → Camp Lyrics Sync** нажмите **Choose Project…** и укажите папку сессии. Выберите нужный бит в **Beat Finder**, если хотите вести отдельный черновик для этого бита. Текст сохраняется в папке проекта.
2. Введите или вставьте текст в редактор на Mac. В **Punch-in line** выберите строку, с которой артисту нужно начать дубль.
3. Нажмите **Share Teleprompter** и разрешите StudioHub доступ к локальной сети, если macOS спросит. Откройте **Камеру** на iPhone, наведите её на QR-код в окне StudioHub и коснитесь ссылки, чтобы открыть телесуфлёр в Safari. Оставьте StudioHub запущенным на Mac. Правки текста и выбранная строка обновляются на iPhone.
4. Если ссылка не открывается в гостевой сети, подключите оба устройства к основной сети студии. На Mac проверьте **Системные настройки → Конфиденциальность и безопасность → Локальная сеть → StudioHub**, затем перезапустите показ через **Stop Sharing** и **Share Teleprompter**. По окончании сессии нажмите **Stop Sharing**.

### Session Passport

1. Подключите StudioHub SSD и откройте **Camp Tools → Session Passport → New Passport**. Из активного **Camp Lyrics Sync** подставляются папка проекта, название и текст. Папку можно указать вручную через **Choose Folder…**.
2. Проверьте **Key**, **Tempo (BPM)** и **Sample rate (Hz)**. Они заполняются текущими показаниями Live Capture при наличии сигнала и подтверждённой частоты. Можно вписать свои значения, модель микрофона, гейн предусилителя и заметки по цепочке и сдаче.
3. Для снимка откройте нужное окно Logic Pro или UAD Console. При запросе разрешите запись экрана, нажмите **Refresh Windows** и выберите окно в **Capture window**. Для паспорта без снимка выберите **No screenshot**.
4. Нажмите **Save Passport**. В папке проекта появится `SessionPassport/` с `passport.json`, карточкой `README.md` и доступными `chain.png` и `lyrics.txt`. Вкладка **History** показывает сохранённые записи из индекса на SSD.

## StudioHub Meter AUv3 в Logic Pro 13

1. Запустите подписанный **StudioHub.app**. Плагин `StudioHubMeterAU` встроен в приложение. Откройте **Settings → AUv3 Plugin (Logic Pro)** и нажмите **Refresh Status**, чтобы проверить статус **Registered with macOS**.
2. В Logic Pro 13 откройте микшер (**X**). На **Stereo Out** или нужном канале откройте слот **Audio FX → Audio Units → StudioHub → Meter**. Если плагин виден в **Logic Pro → Settings → Plug-In Manager** и помечен как не прошедший проверку, выберите **StudioHub: Meter** и нажмите **Reset & Rescan Selection**. [Audio Units в Logic Pro](https://support.apple.com/en-us/guide/logicpro/lgcp22a0dab0/mac), [точечная перепроверка плагина](https://support.apple.com/en-us/122179)
3. В **Beat Finder** отправьте выбранный бит через **Send to AUv3 A/B Reference**. Для файла вне библиотеки нажмите **Add Reference…** в **AUv3 Plugin (Logic Pro)** и выберите моно или стерео WAV, MP3 или FLAC. В списке **A/B References** отображается интегральный LUFS. Аудио и замеры сохраняются в `references/` общего контейнера.
4. В окне Meter нажмите кнопку обновления рядом с **Reference**, выберите трек и переключайтесь между **A Mix** и **B Reference**. **Loudness Match** опирается на трёхсекундный LUFS. При сообщении **Reference is too long for this sample rate** используйте более короткий референс. **Emulation**, **Mono** и **Side-Solo** помогают проверить, как звучит микс в разных условиях.
5. Для своего IR выберите один из пяти **IR profile** в Settings и нажмите **Import WAV IR…** или **Replace WAV IR…**. Поддерживаются моно и стерео WAV до 250 мс. StudioHub запишет профиль в `ir_profiles/`. Вставьте новый экземпляр Meter в Logic и выберите соответствующий пункт **Emulation**, чтобы загрузить этот IR.

## Диагностика

При **Format unavailable** наведите курсор на бейдж файла в **Batch Queue** и прочитайте сообщение. Проверьте, что ffprobe установлен, а файл читается. При пропуске Apollo можно продолжить с Delimit или выбранным пресетом.

После сбоя в той же сессии нажмите **Settings → Diagnostics → Export Diagnostics Log** и сохраните файл `.log`. В нём будут этапы обработки, модели, скорость загрузки и ошибки воркера. Для отчёта приложите лог и укажите пресет и формат входного файла.
