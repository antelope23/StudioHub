# Руководство StudioHub

Подберите бит в **Beat Finder**, перетащите его в Logic Pro или разберите на стемы. Во время записи держите **Metering HUD** рядом с проектом и выведите текст на iPhone. Готовый баунс можно отправить в чат кэмпа из StudioHub.

## Быстрый старт на Mac

1. Подключите **Z Slim** и откройте том в Finder. Создайте на нём папку `StudioHub`, если её ещё нет. Корень кэмпа в этом руководстве — `/Volumes/Z Slim/StudioHub`.
2. Откройте `StudioHub.app`. Если у вас только исходники, откройте `StudioHub.xcodeproj` в Xcode. В **Signing & Capabilities** выберите одну команду **Personal Team** для `StudioHub`, `StudioHubMeterAU` и `StudioHubVocalStripAU` с включённым **Automatically manage signing**. Запустите схему `StudioHub` на **My Mac** (⌘R).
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
| Перебить припев или весь трек | **Beat Finder → В DAW Remake** → **Собрать Remake Kit**. |
| Обработать весь микс | **Restore Only** сохраняет один `restored.wav`. |
| Поймать удачный фрагмент | **⌘⇧S** сохраняет последние 60 секунд через **ShadowPlay**. |
| Отправить готовый баунс | **⌘⇧B** отправляет последний WAV из **Bounces** в чат кэмпа как M4A. |
| Дать артисту текст | **Camp Lyrics Sync → Share Teleprompter** → QR-код на iPhone. |
| Подготовить припев, собрать хор или подогнать обработку по референсу | **Vocal & Mix Lab** → [AI Vocal & Mix Lab в Release 3](#ai-vocal--mix-lab-в-release-3). |

## Beat Finder Pro

- Ищите биты из папки `Beats` или Telegram по названию, артисту и тегам. Сузьте список через **Key / Camelot** и диапазон BPM. В **Settings → Storage → Beat analysis** можно сменить режим анализа библиотеки.
- При открытии вкладки плеер ждёт команды. Щёлкните строку бита, чтобы запустить его с начала, или нажмите **Play** для текущей позиции. Предпрослушивание доступно и во время анализа.
- Щёлкните по волне или перетащите курсор для скраббинга. На паузе меняется только позиция. Клик по цветному сегменту (**Intro**, **Verse**, **Chorus** и другие) запускает воспроизведение с его начала. Кнопка **Drop** появляется, когда известна позиция дропа.
- Слайдер громкости и кнопка **Mute** управляют уровнем предпрослушивания. **Auto-Gain** приближает его к −14 LUFS с учётом запаса до True Peak. **½×** и **×2** переключают счёт BPM в каталоге. Аудио воспроизводится с исходной скоростью.
- Перетащите файл в проект через **Перетащите в Logic**. Для обработки используйте **Добавить в очередь стемов** или **В DAW Remake**. Кнопка **Добавить референс A/B в AUv3** копирует бит в App Group и рассчитывает его громкость.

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

## DAW Remake (Перебивка для Logic Pro 13 и FL Studio)

После базовой настройки SSD и установки инструментов Release 3 выполните команду из корня репозитория. Она подготовит ONNX Runtime, `mido`, `pretty_midi` и проверенные веса Basic Pitch ONNX на Z Slim. Сборка использует `studio-stretch-cli` из папки `bin/` на SSD.

```sh
STUDIOHUB_SSD_ROOT="/Volumes/Z Slim/StudioHub" Scripts/setup_remake_deps.sh
```

1. Откройте **Stem & Remake → DAW Remake (Перебивка)** и добавьте референс. Кнопка **В DAW Remake** в Beat Finder сразу подставляет аудио, доступные BPM, Key и секции.
2. **Hook Loop** (**Быстрый луп припева**) берёт диапазон `Chorus` из Beat Finder в режиме **Авто** и округляет границы до целых тактов. Если диапазон не найден, сборщик выбирает луп по секциям и энергии. Кнопки **8 тактов** и **16 тактов** задают длину вручную. **Full Track** (**Весь трек**) сохраняет весь материал от первого даунбита, включая неполный последний такт.
3. Нажмите **Собрать Remake Kit**. Сборка показывает прогресс и оценку оставшегося времени. Во время записи в DAW она ждёт освобождения входа. MIDI, аудиогиды WAV 48 кГц и ваншоты сохраняются в `outputs/daw_remake/` на SSD.
4. Нажмите **▶** на чипе для прослушки MIDI, WAV или ваншота. Перетащите сам чип в нужную область DAW. **Плавающая палитра** держит эти чипы и аккорды поверх окна DAW, когда вы переключаетесь в Logic или FL Studio.

| DAW | Мастер-MIDI и аудиогиды |
| --- | --- |
| **Logic Pro 13 · Tempo Map** | Откройте `Master_ALL_….mid` через **Файл → Открыть**. В новом проекте появятся карта темпа, маркеры и партии. Поставьте оба `*_logic_raw_bar1.wav` на **1.1.1** с выключенным **Flex & Follow**. [Импорт MIDI в Logic Pro](https://support.apple.com/en-tm/guide/logicpro/lgcpdf6a3851/mac) |
| **FL Studio · Constant-BPM** | Импортируйте `Master_FL_….mid` через **File → Import → MIDI file** с опцией **Import time signatures and tempo**. Этот мастер использует один BPM. Поставьте оба `*_guide_bar1.wav` в начало Playlist с исходной длиной, так как они уже выровнены под этот темп. [Импорт MIDI в FL Studio](https://www.image-line.com/fl-studio-learning/fl-studio-online-manual/html/automation_midiimport.htm) |

Отдельные MIDI-партии используют темп открытого проекта. Кнопки **Вокал → Suno Rescue** и **Вокал → Voice & Choir Lab** передают выровненный вокал вместе с BPM и Key. **Оригинал → Mix & Vocal Matcher** подставляет исходный трек как референс микса.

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

### Паспорт сессии

1. Подключите StudioHub SSD и откройте **Camp Tools → Паспорт сессии → Новый паспорт**. Из активного **Camp Lyrics Sync** подставляются папка проекта, название и текст. Папку можно указать вручную через **Выбрать папку…**.
2. Проверьте **Тональность (Key)**, **Темп (BPM)** и **Частоту дискретизации (Гц)**. Они заполняются текущими показаниями Live Capture при наличии сигнала и подтверждённой частоты. Можно вписать свои значения, модель микрофона, гейн предусилителя и заметки по цепочке и сдаче.
3. Для снимка откройте нужное окно Logic Pro или UAD Console. При запросе разрешите запись экрана, нажмите **Обновить список окон** и укажите **Окно для снимка**. Чтобы сохранить только параметры и заметки, выберите **Без снимка**.
4. Нажмите **Сохранить паспорт**. В папке проекта появится `SessionPassport/` с `passport.json`, карточкой `README.md` и доступными `chain.png` и `lyrics.txt`. Вкладка **История** показывает сохранённые записи из индекса на SSD.

## StudioHub Meter AUv3 в Logic Pro 13

1. Запустите подписанный **StudioHub.app**. Плагин `StudioHubMeterAU` встроен в приложение. Откройте **Settings → AUv3 Plugin (Logic Pro)** и нажмите **Refresh Status**, чтобы проверить статус **Registered with macOS**.
2. В Logic Pro 13 откройте микшер (**X**). На **Stereo Out** или нужном канале откройте слот **Audio FX → Audio Units → StudioHub → Meter**. Если плагин виден в **Logic Pro → Settings → Plug-In Manager** и помечен как не прошедший проверку, выберите **StudioHub: Meter** и нажмите **Reset & Rescan Selection**. [Audio Units в Logic Pro](https://support.apple.com/en-us/guide/logicpro/lgcp22a0dab0/mac), [точечная перепроверка плагина](https://support.apple.com/en-us/122179)
3. В **Beat Finder** отправьте выбранный бит через **Send to AUv3 A/B Reference**. Для файла вне библиотеки нажмите **Add Reference…** в **AUv3 Plugin (Logic Pro)** и выберите моно или стерео WAV, MP3 или FLAC. В списке **A/B References** отображается интегральный LUFS. Аудио и замеры сохраняются в `references/` общего контейнера.
4. В окне Meter нажмите кнопку обновления рядом с **Reference**, выберите трек и переключайтесь между **A Mix** и **B Reference**. **Loudness Match** опирается на трёхсекундный LUFS. При сообщении **Reference is too long for this sample rate** используйте более короткий референс. **Emulation**, **Mono** и **Side-Solo** помогают проверить, как звучит микс в разных условиях.
5. Для своего IR выберите один из пяти **IR profile** в Settings и нажмите **Import WAV IR…** или **Replace WAV IR…**. Поддерживаются моно и стерео WAV до 250 мс. StudioHub запишет профиль в `ir_profiles/`. Вставьте новый экземпляр Meter в Logic и выберите соответствующий пункт **Emulation**, чтобы загрузить этот IR.

## AI Vocal & Mix Lab в Release 3

Откройте **Vocal & Mix Lab** и выберите бит в **Beat Finder**, чтобы использовать его тональность и BPM в вокальной работе. Для первой сессии подготовьте фрагмент припева, сухой лид и нужные дубли в WAV. Сохраняйте исходную точку старта при переносе результата в Logic Pro.

### Подготовка SSD и режимы лицензий

Подключите SSD и выполните команду из корня репозитория после базовой установки. [Быстрый старт](#быстрый-старт-на-mac).

```sh
STUDIOHUB_SSD_ROOT="/Volumes/Z Slim/StudioHub" Scripts/setup_v3_deps.sh
```

Скрипт готовит зависимости V3 и устанавливает `bin/studio-stretch-cli` и `bin/studio-preset-render-cli` на SSD. Статусы `studio-stretch-cli` и опционального `audio-cli` видны в **Settings → SSD Accelerators**. Веса готовятся отдельно на том же SSD. Профили Voice Lab находятся в `models/voice_lab/profiles/<profile_id>/`. Каждый манифест привязан к конкретной стадии, версии, лицензии, контрольной сумме и замеру памяти на M1 Pro. Voice Lab подскажет, если выбранный профиль отсутствует. [Профили Voice Lab](Worker/studio_worker/voice_lab/README.md#ssd-profiles).

Для поддерживаемых GGUF-профилей можно дополнительно собрать `audio.cpp`. Команда ниже требует CMake и инструментов Metal из Xcode. Она ставит `bin/audio-cli` и скачивает только выбранный пакет в `models/gguf/`.

```sh
STUDIOHUB_SSD_ROOT="/Volumes/Z Slim/StudioHub" \
  Scripts/setup_audio_cpp.sh --download-models universr
```

Выберите режим в **Settings → AI Models → License Mode**. **Personal / Camp (Max Quality)** показывает оба лицензионных уровня. **Commercial Safe Only** оставляет профили с подтверждёнными разрешительными условиями для всех используемых частей, включая исходные и конвертированные веса, голос и автоматические замены. Задачи в очереди получают текущий режим при отправке. Уже запущенная задача использует режим, с которым её отправили. При `license_tier_blocked` выберите доступный профиль и проверьте условия его конкретных файлов. Для голоса используйте свой материал или запись, на которую у вас есть разрешение. [Лицензионная матрица](SPEC_V3.md#6-лицензионная-матрица-и-режимы), [источники и атрибуция](THIRD_PARTY_NOTICES.md).

Офлайн-задачи идут последовательно и ждут освобождения входа записи DAW. После завершения нажмите **Reveal Output in Finder**. Успешные задания V3 публикуются в `outputs/v3/<job_uuid>/`. При `unsupported_backend` проверьте файлы и манифест выбранного профиля. При `memory_budget_exceeded` проверьте наличие профиля с замером для выбранного режима и размера входа.

### Suno Rescue и сухой лид

1. В **Suno Rescue** откройте WAV припева и выберите **Suno Spectral Rescue**. Из полного микса StudioHub выделит вокальную шину, разделит лид и бэки, уберёт часть отражений и обработает лид через Apollo и UniverSR. Для уже выделенного вокала включите **Source is a separated vocal**. После **Run Rescue** для полного микса получите совмещённые `vocals_lead.wav`, `vocals_backing.wav` и `instrumental.wav` на 48 кГц.
2. Начните с **De-Sand 12 kHz** для песка и шипящего верха. Вариант **Heavy 8 kHz** срезает больше исходного верха перед восстановлением. UniverSR синтезирует верхнюю полосу. Сравните согласные, дыхание и яркость с исходником на коротком фрагменте. CPU-рендер UniverSR на M1 Pro может занимать несколько минут на 10 секунд моно.
3. Для смены тембра выберите **Dry Lead Extract**. Karaoke и DeReverb подготовят моно `vocals_lead.wav`. Опциональный **DeEffect** помогает с остатками эха и дублей при допустимой лицензии. Нажмите **Send dry lead to Voice Lab** у результата, чтобы взять этот WAV как исходную партию. Для разговорной речи и сухого рэпа предусмотрен отдельный **Dry Rap/Speech Rescue** с MossFormer2. Для пропетого припева используйте один из двух режимов очистки лида.

Для полного микса подготовьте разрешённую правообладателем версию Viperx 1297 в `models/studiohub/viperx-1297/`. Для Apollo в Metal можно добавить `apollo` к списку моделей в команде `setup_audio_cpp.sh --download-models`. Если Metal-профиль недоступен, для Python-пути нужны локальные разрешённые файлы Lew Apollo Vocal v2 в `models/suno-rescue/apollo_vocal_lew/`. Остальные опубликованные веса Rescue могут загружаться в кэш SSD при первом рендере. Локальный DeReverb использует checkpoint anvuew. MVSep Team указан в каталоге как облачный вариант. [Манифест Viperx](Worker/presets/models.json), [манифест Suno Rescue](Worker/presets/models_suno_rescue.json).

### Voice Lab и Folk / Cossack Choir (Казачий хор)

В **Voice & Choir Lab → Voice Conversion** загрузите исходную партию в **Dry vocal WAV** и короткий сухой референс тембра в **Short reference WAV**. Для RVC-MLX укажите **SSD voice checkpoint**. Совместимый файл `.pth` и его `manifest.json` лежат в `models/rvc_voices/<voice_id>/`. Выбор модели запускает только те стадии, для которых на SSD есть подходящие профили.

| Модель | Когда выбирать | Что подготовить |
| --- | --- | --- |
| **YingMusic-SVC Max** | Перенести тембр на выразительную пропетую партию без обучения нового голоса. Базовый вокодер BigVGAN v2 работает на 44,1 кГц. | Короткий WAV-референс и профили YingMusic. Уровень Personal/Camp. |
| **SoulX-Singer Clean** | Перенести тембр на чистый лид с контуром F0. SoulX обрабатывает голос на 24 кГц, затем UniverSR поднимает частоту до 48 кГц. | Короткий WAV-референс и соответствующие профили SoulX и UniverSR. Может быть доступен в Commercial Safe Only. |
| **RVC-MLX 48k** | Использовать уже подготовленный голос с родной частотой 48 кГц. | Голос 48 кГц с RefineGAN или TITAN, подходящий ContentVec или SPIN и профили всех стадий. Текущий каталог относит маршрут к Personal/Camp. |
| **Seed-VC** | Начать с короткого референса и при необходимости адаптировать модель к тембру исполнителя. | В **Few-Shot Fine-Tune** добавьте 60–300 секунд сухих **Training WAVs**. Режим использует 200 шагов по умолчанию. Нужен профиль обучения. Уровень Personal/Camp. |

1. В **Choir & Doubles (2–8 WAV)** выберите **Folk / Cossack Choir (Казачий хор)**. Этот пресет строит 6–8 партий с басовой октавой, открытыми квинтами и верхним голосом. Для рэп-дублей есть **Tight Doubles**, для широкой гармонии **Wide Harmonies**, для госпел-партий **Gospel Choir**.
2. Для хора можно выбрать несколько референсов или файлов .pth. При меньшем числе голосов источники повторяются по партиям. Выберите **Тоника** и **Лад** или нажмите **Из Beat Finder / HUD**, чтобы взять тональность выбранного бита или открытого Metering HUD. **Определить Key** оценивает тональность загруженного WAV и показывает уверенность. Для сухого вокала при уверенности ниже 65% сверьте результат с битом. Оставьте **Export individual dry 48k WAVs** включённым и нажмите **Render Choir**.
3. После рендера включите **Solo** или **Mute** у отдельных партий в плеере и сравните их с общим миксом. В папке результата доступны сухие `voice_01.wav`, `voice_02.wav` и далее, а `voice_layers.json` описывает партии, уровни и панораму. Суммарный микс сохраняется как `voice_mix.wav`.
4. Перетащите сухие mono WAV 48 кГц в Logic на одну стартовую позицию. Каждый голос начинается с нулевого кадра. Так можно выставить панораму и добавить реверберацию и компрессию на шине хора. [Профили, пресеты и формат экспорта Voice Lab](Worker/studio_worker/voice_lab/README.md).

### Auto-Aligner для русских бэков

1. В **Auto-Aligner** загрузите лид в **Lead WAV** и добавьте дубли в **Backing WAVs**. Экспортируйте лид и дубли из Logic с общей начальной позиции.
2. Для фонемного выравнивания выберите **MMS-300M (RU/EN)** и **Russian**, затем вставьте общие слова дублей в **Shared lyrics**. Нужен локальный профиль `models/vocal_align/mms-300m/` с `model.onnx`, `vocab.json` и `manifest.json`. Веса распространяются под CC BY-NC 4.0 и относятся к Personal/Camp. **Textless SSL-DTW** выравнивает без текста и может работать на MFCC/chroma без модельного checkpoint.
3. Настройте **Tightness** по шкале 0–100. **Protect breaths** и **Protect consonants** включены по умолчанию. Нажмите **Align Backings** и прослушайте окончания слов, атаки и вдохи. Каждый дубль получает выровненный WAV 48 кГц и JSON `WarpMap` с временными якорями. Верните WAV в Logic на исходную точку старта. [Режимы и установка профилей Auto-Aligner](Worker/studio_worker/vocal_align/README.md).

### Pitch Editor

1. Откройте моно WAV в **Pitch Editor**. Редактор показывает нотные блоки и измеренную кривую высоты. Для локального анализа без контура SwiftF0 доступен YIN.
2. Перетащите блок вверх или вниз для изменения ноты. Удерживайте **Option** для плавного сдвига. Передвиньте край блока, чтобы поправить длительность. Установите тональность через **Тоника** и **Лад**, **Из Beat Finder / HUD** или **Определить Key**. Нажмите **Snap to Key** для выбранной ноты или всех незаблокированных нот при пустом выделении.
3. Используйте **Preview** для проверки правок и регуляторы формант и уровня для локального прослушивания. **HQ Neural Bounce** доступен, когда высота озвученной ноты сдвинута больше чем на два полутона. Для рендера нужен установленный профиль **SoulX-Singer Clean**. Worker пересинтезирует исходник по отредактированной кривой F0, применяет временную карту и сохраняет `pitch_bounce.wav` на SSD. [Контракты Pitch Editor](Packages/StudioPitchEditor/README.md).

### Creative AI

- **ACE-Step 1.5 Vocal-to-BGM**. Выберите сухой хук длиной до 30 секунд и заполните **Style prompt**, например `dark trap, sparse piano, deep 808`. BPM берётся из Beat Finder. Тональность можно выбрать через **Тоника** и **Лад**, **Из Beat Finder / HUD** или **Определить Key**. Можно добавить текст в **Lyrics (optional)**. Нажмите **Run Creative AI**. При наличии весов Turbo использует хук как условие по времени и гармонии и создаёт `background_music.wav`. Проверьте вступления и ритм по фразам перед переносом в Logic.
- **SAM-Audio**. Введите короткое описание звука в **Sound to separate**, например `hand claps`. Выберите **Isolate sound** для выделения цели или **Remove sound** для её удаления. В папке результата доступны `target.wav` и `residual.wav` при наличии совместимого MLX-профиля. Условия SAM License относят этот профиль к Personal/Camp. [Модели и подготовка Creative AI](Worker/studio_worker/creative_ai/README.md).

Чтобы заранее загрузить закреплённые веса Vocal-to-BGM на SSD, выполните из корня репозитория.

```sh
export STUDIOHUB_SSD_ROOT="/Volumes/Z Slim/StudioHub"
PYTHONPATH="$PWD/Worker" "$STUDIOHUB_SSD_ROOT/.venv/bin/python" -B -m studio_worker.creative_ai.assets mlx \
  acestep-5Hz-lm-0.6B ace-qwen3-embedding-0.6b ace-vae acestep-v15-turbo
```

Для SAM-Audio эта же команда принимает `sam-t5-base sam-audio-small-fp16` после `mlx`. Проверьте условия модели до загрузки. [Манифест Creative AI](Worker/presets/models_creative.json).

### Vocal Strip AUv3 и White-Box Reference Matcher в Logic Pro 13

1. Откройте подписанный **StudioHub.app**. В **Settings → AUv3 Vocal Strip (Logic Pro)** нажмите **Refresh Status**. В микшере Logic (**X**) откройте слот **Audio FX → Audio Units → StudioHub → Vocal Strip**. При ошибке проверки в **Logic Pro → Settings → Plug-In Manager** выберите только **StudioHub: Vocal Strip** и нажмите **Reset & Rescan Selection**. Идентификатор Vocal Strip для диагностики — `aufx / STVS / STHB`. [Plug-In Manager в Logic Pro](https://support.apple.com/guide/logicpro/lgcp9e26ef17/mac).
2. Для сатурации нажмите **Import .nam…** в настройках StudioHub. Поддерживаются моно WaveNet A1/A2 до 16 МиБ и с lookback до 32 768 сэмплов. Файл попадает в `nam_profiles/` общего контейнера. Заново вставьте **Vocal Strip** и выберите файл в **NAM Profile**. Настройте drive через **Input Gain**, затем сравняйте громкость через **Output Gain**. На стереоканале одна модель применяется независимо к каждому каналу. [Совместимость .nam](Packages/StudioVocalDSP/README.md).
3. В **Mix & Vocal Matcher** выберите **Vocal Chain (DiffVox)** для лида или **Mastering (46-param White-Box)** для полного микса. Укажите исходник и **Аудиореференс**, затем нажмите **Match Reference**. Для мастеринга используйте сопоставимые 15–30-секундные участки. Если AFx-Rep ещё отсутствует на SSD, поместите закреплённый `afx-rep.ckpt` в `models/mix_matcher/`. Обоим режимам для эталонного предпросмотра нужен `studio-preset-render-cli`. [Ревизия и контрольная сумма AFx-Rep](Worker/studio_worker/mix_matcher/afx-rep.manifest.json).
4. Нажмите **Save Preset to AUv3**. Валидированный `StudioHubPresetJSON` версии `1` копируется из результата на SSD в `~/Library/Group Containers/<TeamID>.com.studiohub.shared/vocal_presets/<id>.json` для **Vocal Chain** или `~/Library/Group Containers/<TeamID>.com.studiohub.shared/presets/<id>.json` для **Mastering**. `<TeamID>` соответствует вашей Personal Team. После импорта заново вставьте Vocal Strip и выберите имя в **White-Box Preset**. **Manual** возвращает ручную цепь Vocal Strip.

Откройте **Fitted Parameters & Measurements**, чтобы увидеть параметры подгонки и замеры эталонного рендера, включая полную 46-параметрическую модель мастеринга. **AUv3 Preset Parameters** показывает JSON, который будет загружен в плагин. Сравните LUFS и true peak предпросмотра с референсом.

Схема v1 задаёт шесть полос EQ, динамический EQ, двухполосный деэссер, трёхполосную компрессию, насыщение, оптокомпрессию, транзиенты, M/S ширину, реверберацию и дилей. Она требует `schema_version: 1`, совпадение `id` с именем файла и значения в диапазонах схемы. Входное и выходное усиление ограничено ±24 дБ. Коэффициент компрессии лежит в диапазоне 1–20. Отдельного поля лимитера нет. Подгонка защищает суббас и калибрует выходное усиление с учётом true peak. Поле `target_lufs` хранит желаемую громкость. Уровень в AU определяют записанные гейны. [Схема и диапазоны v1](SPEC_V3.md#2-studiohubpresetjson), [метрики White-Box Matcher](Worker/studio_worker/mix_matcher/README.md).

Для своего v1-пресета с модельным насыщением нужен пакет в `vocal_models/<model_id>/` общего контейнера. `nam_a2` принимает .nam A2 Full/Lite на родной частоте сессии. `rtneural_s4d` принимает малый JSON-экспорт `s4d-kernel-v1`. Манифест фиксирует файл, SHA‑256, лицензию и частоту сессии. Офлайн-рендер читает тот же пакет из `models/vocal_strip_rt/<model_id>/` на SSD. Обычный импорт через **Import .nam…** добавляет файл для ручного **NAM Profile**.

## Диагностика

При **Format unavailable** наведите курсор на бейдж файла в **Batch Queue** и прочитайте сообщение. Проверьте, что ffprobe установлен, а файл читается. При пропуске Apollo можно продолжить с Delimit или выбранным пресетом.

После сбоя в той же сессии нажмите **Settings → Diagnostics → Export Diagnostics Log** и сохраните файл `.log`. В нём будут этапы обработки, модели, скорость загрузки и ошибки воркера. Для отчёта приложите лог и укажите пресет и формат входного файла.
