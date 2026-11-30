# StudioHub на студийном кэмпе

Подберите бит в **Beat Finder**, перетащите его в Logic Pro или разберите на стемы. Во время записи держите **Metering HUD** рядом с проектом и выведите текст на iPhone. Готовый баунс можно отправить в чат кэмпа из StudioHub.

## Первый запуск на Mac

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

## Четыре вкладки

| Вкладка | Что делать на кэмпе |
| --- | --- |
| **Beat Finder** | Положите аудио в `Beats` или дождитесь импорта из Telegram. Ищите по названию, артисту или тегам, сужайте выбор по BPM и **Key / Camelot**. У выбранного бита видно волну, а при наличии данных — структуру и точку дропа. Щёлкните по любой части строки, чтобы сразу услышать бит с начала. Прослушивание доступно, пока BPM и тональность вычисляются или если анализ завершился ошибкой. Кнопка **Play from Drop** запускает прослушивание с найденной точки дропа. **½× BPM** меняет отображаемый темп между половинным и двойным счётом. Потяните **Drag to Logic** на дорожку Logic Pro или нажмите **Send to Stem Studio**. |
| **Stem Studio** | Добавьте один или несколько файлов в **Batch Queue**, выберите **Preset** и нажмите **Render** или **Render Queue**. |
| **Camp Tools** | В **Camp Bounce Bot** выберите папку WAV-баунсов Logic и отправляйте последний готовый микс в Telegram. В **Camp Lyrics Sync** выберите папку проекта, редактируйте текст и делитесь телесуфлёром. |
| **Settings** | В **Storage** задайте корень SSD, папку **Beats** внутри него, **Bounces** и при необходимости **Telegram Downloads** для файлов из Telegram Desktop. **Beat analysis** задаёт режим анализа каталога. В секции **Telegram** укажите ID канала, ID чата и токен бота. |

## Menu Bar, Floating HUD и хоткеи

Иконка волны в строке меню macOS показывает тональность и BPM, когда они определены. По клику открывается панель с показаниями, статусом SSD, кнопками **ShadowPlay**, **Bounce to Telegram** и **Open StudioHub**.

Нажмите **Show Metering HUD**, чтобы держать плавающую панель поверх Logic. **Short-term** показывает громкость за короткий интервал, **Integrated** и **True Peak** показывают накопленную громкость и максимальный пик в dBTP с последнего сброса. Нажмите **Reset** или щёлкните по одному из этих двух чисел, чтобы начать новое измерение. По **Phase correlation** можно заметить участки, которые стоит проверить в моно. Для проверки включите воспроизведение в Logic или браузере. При сообщении **Zero stream** проверьте разрешение через **Open Privacy Settings** и нажмите **Retry Capture**. Если macOS предложит перезапуск, откройте StudioHub заново.

В меню **Key & BPM response** выберите **Fast (2s)** для быстрого переключения битов, **Studio (6s)** для обычной работы или **Locked (12s)** для более устойчивых показаний. Число показывает время, которое должен продержаться новый результат детектора. По умолчанию выбран **Studio**. Кнопка **Lock** фиксирует текущие Key и BPM до нажатия **Unlock**.

| Глобальный хоткей | Действие |
| --- | --- |
| **⌘⇧S** | **ShadowPlay** сохраняет до 60 секунд из конца текущего захвата системного аудио. Ищите `ShadowPlay-*.wav` в корне `/Volumes/Z Slim/StudioHub`. Нажмите сочетание сразу после фристайла или удачного фрагмента. |
| **⌘⇧B** | **Bounce to Telegram** отправляет M4A-версию последнего готового WAV из папки **Bounces** в настроенный чат. Перед нажатием проверьте имя файла в **Camp Tools**. |

Сочетания работают при запущенном StudioHub, в том числе когда активен Logic. Те же действия доступны из строки меню.

## Стемы для Logic Pro

1. Перетащите аудиофайлы в **Batch Queue** или выберите несколько через **Choose Audio…**. Кнопка **×** убирает указанный трек из очереди.
2. Выберите один **Preset** для всей очереди. Под ним указан состав обработки и результат. **Balanced** использует четыре перекрывающихся окна и FP16 там, где модель его поддерживает. **Ultra** использует восемь окон и FP32. **Fast Preview** использует FP16 и два перекрывающихся окна.
3. Нажмите **Render** или **Render Queue**. Треки обрабатываются по одному. Прогресс показывает скачивание весов, номер модели, долю пройденных чанков и оценку оставшегося времени, когда она доступна. При активном входе записи DAW рендер приостанавливается и автоматически продолжается после освобождения входа. **Cancel** прерывает рендер и оставляет текущий и ожидающие треки в очереди.
4. В секции **Results** нажмите **Show in Finder** напротив нужного трека. Папка на SSD называется `TrackName [PresetName]`. При повторном рендере StudioHub добавляет `(2)`, `(3)` и далее. WAV-файлы сохраняются в стерео 44,1 кГц Float. Импортируйте их на общую начальную позицию в Logic.

| Пресет | Обработка и результат |
| --- | --- |
| **Fast Preview** | Один проход BS-RoFormer-SW FP16. Шесть стемов для быстрой примерки. |
| **Clean Instrumental** | Becruily Deux выделяет вокал, который вычитается из микса. Результат — `instrumental.wav`. |
| **Studio Instrumental** | HyperACE v2 Inst, Becruily Deux и инструментальный остаток SCNet XL IHF усредняются по отсчётам (`avg_wave`). Результат — `instrumental.wav`. |
| **Clean Acapella** | HyperACE v2 Vocals и Viperx 1297 усредняются по отсчётам. Результат — `vocals.wav`. Тумблер **Also export instrumental.wav** добавляет инструментальный остаток. |
| **Full Beat 6-Stem** | Один проход BS-RoFormer-SW. Результат — `bass.wav`, `drums.wav`, `guitar.wav`, `piano.wav`, `vocals.wav`, `other.wav`. |
| **Pro Beat + Drum Kit 10-Stem** | Ансамбль вокала, затем BS-RoFormer-SW и SCNet XL IHF для ударных, затем DrumSep. Результат — пять музыкальных стемов и пять дорожек ударных в `drumsep/`. **Export Drum-to-MIDI** добавляет `drumsep/drums.mid`. |
| **Drum-to-MIDI Only** | Выделение общей дорожки ударных, DrumSep и `drums.mid` в папке результата. Для готовой дорожки ударных включите **Source is already drums**, чтобы начать сразу с DrumSep. |

Включите **Settings → Stem Studio → Keep intermediate stems**, если для дальнейшей работы нужны `vocal_free.wav` или `drum_free.wav` из Pro Beat. По умолчанию промежуточные WAV удаляются после обработки.

### Восстановление MP3

В поддерживаемых пресетах включите **Apollo** для MP3 с известным битрейтом до **192 кбит/с включительно**. **Delimit** обрабатывает сильно лимитированный микс. **Invert-clean** по умолчанию включён и очищает вокальный остаток перед сборкой восстановленного микса. Для измерения битрейта нужен `ffprobe`. На lossless-источниках Apollo пропускается. **Keep intermediate stems** сохраняет обработанный `restored_mix.wav`.

### Drum-to-MIDI и свой DrumSep

Перетащите `drums.mid` на дорожку программного инструмента в Logic. Назначьте ударный набор и сверьте сетку с оригиналом. MIDI использует General MIDI на канале 10. Если **Drum-to-MIDI Only** не находит устойчивый темп, StudioHub сообщает об этом и записывает MIDI с темпом 120 BPM.

Чтобы использовать свою модель, положите `BS-RoFormer-DrumSep-5stem.ckpt` и её конфиг `.yaml` или `.yml` с тем же именем в `/Volumes/Z Slim/StudioHub/models/custom/`. Для конфига требуется `audio.sample_rate: 44100`. Оба пресета с DrumSep автоматически подхватят этот чекпойнт. Для MDX23C-DrumSep используется FP32. В Pro Beat его райд и крэш сводятся в один WAV `cymbals.wav`, а для MIDI анализируются отдельно.

### Отчёт об ошибке

После сбоя в той же сессии нажмите **Settings → Diagnostics → Export Diagnostics Log** и сохраните файл `.log`. В нём будут этапы обработки, модели, скорость загрузки и ошибки воркера. Для отчёта приложите лог и укажите пресет и формат входного файла.

## Telegram и отправка баунса

### Подключите канал с битами и чат кэмпа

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

### Отправьте баунс из Logic

1. В **Camp Tools → Camp Bounce Bot** нажмите **Choose Bounces…** и выберите папку, в которую Logic будет писать WAV.
2. Сделайте bounce в формате WAV в выбранную папку. Когда Logic допишет файл, его имя появится вместо **Waiting for a finished WAV bounce**.
3. Если к версии нужна пометка, впишите её в **Optional note**. Нажмите **Send Latest Bounce** или **⌘⇧B**. В чате появится аудио в M4A с подписью, включающей доступные BPM, тональность и интегральную громкость из исходного WAV.

## Camp Lyrics Sync на iPhone

1. Подключите Mac и iPhone к одной сети Wi‑Fi. В **Camp Tools → Camp Lyrics Sync** нажмите **Choose Project…** и укажите папку сессии. Выберите нужный бит в **Beat Finder**, если хотите вести отдельный черновик для этого бита. Текст сохраняется в папке проекта.
2. Введите или вставьте текст в редактор на Mac. В **Punch-in line** выберите строку, с которой артисту нужно начать дубль.
3. Нажмите **Share Teleprompter** и разрешите StudioHub доступ к локальной сети, если macOS спросит. Откройте **Камеру** на iPhone, наведите её на QR-код в окне StudioHub и коснитесь ссылки, чтобы открыть телесуфлёр в Safari. Оставьте StudioHub запущенным на Mac. Правки текста и выбранная строка обновляются на iPhone.
4. Если ссылка не открывается в гостевой сети, подключите оба устройства к основной сети студии. На Mac проверьте **Системные настройки → Конфиденциальность и безопасность → Локальная сеть → StudioHub**, затем перезапустите показ через **Stop Sharing** и **Share Teleprompter**. По окончании сессии нажмите **Stop Sharing**.
