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
| **Beat Finder** | Ищите аудио из папки `Beats` или Telegram по названию, артисту и тегам. Используйте фильтры BPM и **Key / Camelot**, прослушивайте бит и отправляйте его в Logic, Stem Studio или в референсы AUv3. |
| **Stem Studio** | Добавьте аудио в **Batch Queue**, выберите **Preset** и опции **Post-FX / Phase**, затем прослушайте готовые стемы в **Audition**. |
| **Camp Tools** | В **Bounce & Lyrics** отправляйте баунсы и редактируйте текст. В **Session Passport** сохраняйте параметры записи и снимки для следующих сессий. |
| **Settings** | Задайте папки и режим **Beat analysis** в **Storage**, настройте Telegram и управляйте общими референсами и IR в **AUv3 Plugin (Logic Pro)**. |

## Прослушивание в Beat Finder

- Щёлкните строку бита, чтобы начать прослушивание с начала. Оно доступно и во время анализа. Щёлкните по волне или перетащите курсор для скраббинга. Цветные секции (**Intro**, **Verse**, **Drop**, **Chorus** и другие) позволяют перейти к началу участка. **Play from Drop** запускает бит с найденного дропа.
- Пробел ставит бит на паузу и продолжает воспроизведение, **↑/↓** переключают биты, **←/→** перематывают на 5 секунд, **D** переходит к дропу. Горячие клавиши работают, когда курсор находится вне поля ввода.
- Слайдер громкости и кнопка рядом с ним управляют уровнем и Mute. **Auto-Gain** подбирает громкость предпрослушивания к −14 LUFS с учётом запаса до True Peak. **½×** и **×2** переключают половинный и двойной счёт BPM.
- Потяните **Drag to Logic** в проект Logic Pro, нажмите **Send to Stem Studio** для разделения или **Send to AUv3 A/B Reference** для сравнения с миксом. StudioHub скопирует выбранный бит в App Group и рассчитает его громкость.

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
3. Выберите нужные опции **Post-FX / Phase** и нажмите **Render** или **Render Queue**. Треки обрабатываются по одному. Прогресс показывает этап, скачивание весов, номер модели, долю пройденных чанков и оценку оставшегося времени, когда она доступна. При активном входе записи DAW рендер приостанавливается и автоматически продолжается после освобождения входа. **Cancel** прерывает рендер и оставляет текущий и ожидающие треки в очереди.
4. В секции **Audition** внизу открывается первый готовый набор WAV-стемов. Для очереди используйте **Track** и выбирайте набор по имени. **Show in Finder** в секции **Results** выбирает тот же набор для прослушивания и показывает его папку на SSD.
5. Когда стемы готовы к переносу, откройте их через **Show in Finder** и импортируйте на общую начальную позицию в Logic. Папка называется `TrackName [PresetName]`. При повторном рендере StudioHub добавляет `(2)`, `(3)` и далее. WAV-файлы сохраняются в стерео 44,1 кГц Float.

| Пресет | Обработка и результат |
| --- | --- |
| **Fast Preview** | Один проход BS-RoFormer-SW FP16. Шесть стемов для быстрой примерки. |
| **Clean Instrumental** | Becruily Deux выделяет вокал, который вычитается из микса. Результат — `instrumental.wav`. |
| **Studio Instrumental** | HyperACE v2 Inst, Becruily Deux и инструментальный остаток SCNet XL IHF усредняются по отсчётам (`avg_wave`). Результат — `instrumental.wav`. |
| **Clean Acapella** | HyperACE v2 Vocals и Viperx 1297 усредняются по отсчётам. Результат — `vocals.wav`. Тумблер **Also export instrumental.wav** добавляет инструментальный остаток. |
| **Full Beat 6-Stem** | Один проход BS-RoFormer-SW. Результат — `bass.wav`, `drums.wav`, `guitar.wav`, `piano.wav`, `vocals.wav`, `other.wav`. |
| **Pro Beat + Drum Kit 10-Stem** | Ансамбль вокала, затем BS-RoFormer-SW и SCNet XL IHF для ударных, затем DrumSep. Результат — пять музыкальных стемов и пять дорожек ударных в `drumsep/`. **Export Drum-to-MIDI** добавляет `drumsep/drums.mid`. |
| **Drum-to-MIDI Only** | На выходе `drums.mid`. Для готовой дорожки ударных включите **Source is already drums**, чтобы начать сразу с DrumSep. |

Включите **Settings → Stem Studio → Keep intermediate stems**, если для дальнейшей работы нужны `vocal_free.wav` или `drum_free.wav` из Pro Beat. По умолчанию промежуточные WAV удаляются после обработки.

### Phase Fix, Post-FX и Multi-Stem Audition

- **Phase Fix (STFT Phase Swapper)** берёт амплитудный спектр из оценки HyperACE v2 и фазу из Deux для инструментала или Viperx 1297 для вокала. Опция доступна в **Clean Instrumental**, **Studio Instrumental**, **Clean Acapella** и **Pro Beat + Drum Kit 10-Stem**.
- **DeReverb** уменьшает реверберацию вокала. **DeNoise / DeBleed** очищает вокал или инструментал в зависимости от пресета. **Karaoke Lead / Back** заменяет общий вокальный стем файлами `vocals_lead.wav` и `vocals_backing.wav`. Доступные переключатели меняются с пресетом.
- **Audition** воспроизводит WAV из папки результата, включая `drumsep/` и сохранённые промежуточные WAV, на общей шкале времени. Перематывайте ползунком и используйте **Solo**, **Mute** и **Gain** на каждой дорожке. Уровни и заглушение действуют на прослушивание. Для экспорта используйте исходные WAV из папки результата.

### Восстановление MP3

В поддерживаемых пресетах включите **Apollo** для MP3 с известным битрейтом до **192 кбит/с включительно**. **Delimit** обрабатывает сильно лимитированный микс. **Invert-clean** по умолчанию включён и очищает вокальный остаток перед сборкой восстановленного микса. Для измерения битрейта нужен `ffprobe`. На lossless-источниках Apollo пропускается. **Keep intermediate stems** сохраняет обработанный `restored_mix.wav`.

### Drum-to-MIDI и свой DrumSep

Перетащите `drums.mid` на дорожку программного инструмента в Logic. Назначьте ударный набор и сверьте сетку с оригиналом. MIDI использует General MIDI на канале 10. Если **Drum-to-MIDI Only** не находит устойчивый темп, StudioHub сообщает об этом и записывает MIDI с темпом 120 BPM.

Чтобы использовать свою модель, положите `BS-RoFormer-DrumSep-5stem.ckpt` и её конфиг `.yaml` или `.yml` с тем же именем в `/Volumes/Z Slim/StudioHub/models/custom/`. Для конфига требуется `audio.sample_rate: 44100`. Оба пресета с DrumSep автоматически подхватят этот чекпойнт. Для MDX23C-DrumSep используется FP32. В Pro Beat его райд и крэш сводятся в один WAV `cymbals.wav`, а для MIDI анализируются отдельно.

### Отчёт об ошибке

После сбоя в той же сессии нажмите **Settings → Diagnostics → Export Diagnostics Log** и сохраните файл `.log`. В нём будут этапы обработки, модели, скорость загрузки и ошибки воркера. Для отчёта приложите лог и укажите пресет и формат входного файла.

## StudioHub Meter в Logic Pro 13

1. Запустите подписанный **StudioHub.app**. Плагин `StudioHubMeterAU` встроен в приложение. Откройте **Settings → AUv3 Plugin (Logic Pro)** и нажмите **Refresh Status**, чтобы проверить статус **Registered with macOS**.
2. В Logic Pro 13 откройте микшер (**X**). На **Stereo Out** или нужном канале откройте слот **Audio FX → Audio Units → StudioHub → Meter**. Если плагин виден в **Logic Pro → Settings → Plug-In Manager** и помечен как не прошедший проверку, выберите только **StudioHub: Meter** и нажмите **Reset & Rescan Selection**. [Audio Units в Logic Pro](https://support.apple.com/en-us/guide/logicpro/lgcp22a0dab0/mac), [точечная перепроверка плагина](https://support.apple.com/en-us/122179)
3. В **Beat Finder** отправьте выбранный бит через **Send to AUv3 A/B Reference**. Для файла вне библиотеки нажмите **Add Reference…** в **AUv3 Plugin (Logic Pro)** и выберите моно или стерео WAV, MP3 или FLAC. В списке **A/B References** отображается интегральный LUFS. Аудио и замеры сохраняются в `references/` общего контейнера.
4. В окне Meter нажмите кнопку обновления рядом с **Reference**, выберите трек и переключайтесь между **A Mix** и **B Reference**. **Loudness Match** опирается на трёхсекундный LUFS. При сообщении **Reference is too long for this sample rate** используйте более короткий референс. **Emulation**, **Mono** и **Side-Solo** помогают проверить, как звучит микс в разных условиях.
5. Для своего IR выберите один из пяти **IR profile** в Settings и нажмите **Import WAV IR…** или **Replace WAV IR…**. Поддерживаются моно и стерео WAV до 250 мс. StudioHub запишет профиль в `ir_profiles/`. Вставьте новый экземпляр Meter в Logic и выберите соответствующий пункт **Emulation**, чтобы загрузить этот IR.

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

## Session Passport для повторных дублей

1. Подключите StudioHub SSD и откройте **Camp Tools → Session Passport → New Passport**. Из активного **Camp Lyrics Sync** подставляются папка проекта, название и текст. Папку можно указать вручную через **Choose Folder…**.
2. Проверьте **Key**, **Tempo (BPM)** и **Sample rate (Hz)**. Они заполняются текущими показаниями Live Capture при наличии сигнала и подтверждённой частоты. Можно вписать свои значения, модель микрофона, гейн предусилителя и заметки по цепочке и сдаче.
3. Для снимка откройте нужное окно Logic Pro или UAD Console. При запросе разрешите запись экрана, нажмите **Refresh Windows** и выберите окно в **Capture window**. Для паспорта без снимка выберите **No screenshot**.
4. Нажмите **Save Passport**. В папке проекта появится `SessionPassport/` с `passport.json`, карточкой `README.md` и доступными `chain.png` и `lyrics.txt`. Вкладка **History** показывает сохранённые записи из индекса на SSD.
