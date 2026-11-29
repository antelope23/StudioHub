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
| **Beat Finder** | Положите аудио в `Beats` или дождитесь импорта из Telegram. Ищите по названию, артисту или тегам, сужайте выбор по BPM и **Key / Camelot**. У выбранного бита видно волну, а при наличии данных — структуру и точку дропа. Нажмите **Play from Drop** или **Play from Start** для прослушивания. **½× BPM** меняет отображаемый темп между половинным и двойным счётом. Потяните **Drag to Logic** на дорожку Logic Pro или нажмите **Send to Stem Studio**. |
| **Stem Studio** | Перетащите аудиофайл или откройте его через **Choose Audio…**. Выберите **Preset**, **Quality** и нужные опции, затем нажмите **Render Stems**. |
| **Camp Tools** | В **Camp Bounce Bot** выберите папку WAV-баунсов Logic и отправляйте последний готовый микс в Telegram. В **Camp Lyrics Sync** выберите папку проекта, редактируйте текст и делитесь телесуфлёром. |
| **Settings** | В **Storage** задайте корень SSD, папку **Beats** внутри него, **Bounces** и при необходимости **Telegram Downloads** для файлов из Telegram Desktop. **Beat analysis** задаёт режим анализа каталога. В секции **Telegram** укажите ID канала, ID чата и токен бота. |

## Menu Bar, Floating HUD и хоткеи

Иконка волны в строке меню macOS показывает тональность и BPM, когда они определены. По клику доступны показания громкости, статус SSD, **ShadowPlay**, **Bounce to Telegram** и **Open StudioHub** для возврата в основное окно.

Нажмите **Show Metering HUD**, чтобы держать плавающую панель поверх Logic. **Short-term** показывает громкость за короткий интервал, **Integrated** — за текущий захват, **True Peak** — пиковый уровень в dBTP. По **Phase correlation** можно заметить участки, которые стоит проверить в моно. Для проверки включите воспроизведение в Logic или браузере. При сообщении **Zero stream** проверьте разрешение через **Open Privacy Settings** и нажмите **Retry Capture**. Если macOS предложит перезапуск, откройте StudioHub заново.

| Глобальный хоткей | Действие |
| --- | --- |
| **⌘⇧S** | **ShadowPlay** сохраняет до 60 секунд из конца текущего захвата системного аудио. Ищите `ShadowPlay-*.wav` в корне `/Volumes/Z Slim/StudioHub`. Нажмите сочетание сразу после фристайла или удачного фрагмента. |
| **⌘⇧B** | **Bounce to Telegram** отправляет M4A-версию последнего готового WAV из папки **Bounces** в настроенный чат. Перед нажатием проверьте имя файла в **Camp Tools**. |

Сочетания работают при запущенном StudioHub, в том числе когда активен Logic. Те же действия доступны из строки меню.

## Стемы для Logic Pro

Начните с **BS-RoFormer-SW → Balanced** для быстрого разбора. **Balanced** использует FP16 и четыре перекрывающихся окна. **Ultra** использует FP32 и восемь перекрывающихся окон. Рендер в Ultra обычно занимает больше времени и подходит для финального прохода. На стандартных этапах Ultra усредняет результаты двух моделей вокала (BS-RoFormer-SW и HyperACE v2 vocals) и двух моделей ударных (BS-RoFormer-SW и SCNet XL IHF).

| Пресет | Что меняется и когда выбрать |
| --- | --- |
| **BS-RoFormer-SW** | Стандартные модели под выбранный **Quality**. Начните с него, если нужны все основные стемы или минус без вокала. |
| **Becruily Deux** | На вокальном этапе используется Mel-Band RoFormer Deux. Попробуйте вариант, если в голосе после первого рендера слышен инструментал. |
| **InstV7n** | Модель выделяет инструментал, а вокал вычисляется из остатка. Удобно сравнить `vocal_free.wav`, когда цель — подготовить минус под новый куплет. |
| **HyperACE v2 vocals** | На вокальном этапе работает HyperACE v2. Выберите его, чтобы отдельно оценить результат этой модели на а капелле. |
| **Viperx 1297** | Другой чекпойнт BS-RoFormer на вокальном этапе. Сравните припев или плотные бэки с результатом стандартного пресета. |
| **SCNet XL IHF** | SCNet используется на этапе выделения общей дорожки ударных. Подходит для сравнения `drums.wav` и `drum_free.wav` перед пересборкой ударных в Logic. |

После рендера нажмите **Show Output in Finder**. Каждый рендер получает свою папку в `outputs/` на Z Slim. В ней лежат стерео WAV 44,1 кГц с вокалом, ударными, басом, гитарой, фортепиано и остатком. В `vocal_free.wav` вычтен вокал, а в `drum_free.wav` вычтены вокал и ударные. Импортируйте нужные стемы в Logic с общей начальной позиции. Если появляется **Auto-paused · DAW input active**, обработка продолжится, когда вход записи освободится.

### Восстановление MP3

Для MP3 с известным битрейтом до **192 кбит/с включительно** включите **Apollo**. Модель Apollo Lew Universal обрабатывает микс перед разделением, а в выходной папке появляется `restored_mix.wav`. **Delimit** пытается вернуть динамику сильно лимитированному миксу. **Invert-clean** по умолчанию включён и очищает вокальный остаток перед сборкой восстановленного микса. Для измерения битрейта нужен `ffprobe`. На lossless-источниках обработка Apollo пропускается.

### Drum-to-MIDI и свой DrumSep

1. Включите **Drum-to-MIDI** перед рендером. StudioHub разложит `drums.wav` на компоненты и определит темп и сетку. В `drumsep/` появятся WAV-файлы компонентов и `drums.mid`.
2. Перетащите `drums.mid` на дорожку программного инструмента в Logic. Назначьте ударный набор и сверьте сетку с оригиналом. MIDI использует ноты ударных General MIDI на канале 10.
3. Для своей модели скопируйте `BS-RoFormer-DrumSep-5stem.ckpt` и её конфиг `BS-RoFormer-DrumSep-5stem.yaml` (или `.yml` с тем же именем) в `/Volumes/Z Slim/StudioHub/models/custom/`. Используйте конфиг от этих весов с `audio.sample_rate` равным `44100`. При следующем рендере с **Drum-to-MIDI** StudioHub автоматически выберет этот чекпойнт. Если файла весов в папке нет, используется MDX23C-DrumSep.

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
