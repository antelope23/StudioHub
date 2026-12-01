import StudioMLBridge
import StudioQuickHelp

enum VocalRecipe: String, CaseIterable, Identifiable {
    case suno = "Спасти припев из Suno"
    case choir = "Собрать Казачий хор"
    case conversion = "Мужской лид → Женский припев"
    case align = "Выровнять русские бэки"
    case matcher = "Снять саунд с референса"

    var id: Self { self }

    var tool: VocalMixLab.Tool {
        switch self {
        case .suno: .suno
        case .choir, .conversion: .voice
        case .align: .align
        case .matcher: .matcher
        }
    }

    var inputHint: String {
        switch self {
        case .suno: "Добавьте WAV припева из Suno с вокалом и инструменталом."
        case .choir: "Добавьте сухой лид и короткие сольные WAV голосов для хора."
        case .conversion: "Добавьте сухой мужской лид и 10–25 с сухого женского вокала для тембра."
        case .align: "Добавьте WAV лида и бэков с общей точки старта и вставьте слова."
        case .matcher: "Добавьте сухой лид и WAV обработанного вокала, чей звук хотите повторить."
        }
    }

    var summary: String {
        switch self {
        case .suno: "Готовит Suno Spectral Rescue с De-Sand 12 kHz."
        case .choir: "Настраивает Казачий хор на 6 отдельных сухих партий."
        case .conversion: "Готовит смену тембра и включает Studio Post-DSP."
        case .align: "Выбирает MMS-300M и сохраняет вдохи и согласные."
        case .matcher: "Готовит подгонку обработки лида в режиме Vocal Chain."
        }
    }

    var personalCampFeature: String? {
        switch self {
        case .suno: "Suno Spectral Rescue"
        case .align: "MMS-300M"
        default: nil
        }
    }

    func licenseHint(commercialOnly: Bool) -> String? {
        guard commercialOnly, let feature = personalCampFeature else { return nil }
        return "Для \(feature) выберите Personal / Camp в Settings → Модели ИИ."
    }
}

extension VocalMixLab.Tool: StudioWorkspaceTool {
    var title: String { rawValue }

    var systemImage: String {
        switch self {
        case .suno: "waveform.badge.magnifyingglass"
        case .voice: "person.2.wave.2"
        case .align: "align.horizontal.left"
        case .pitch: "pianokeys"
        case .matcher: "slider.horizontal.3"
        case .creative: "sparkles"
        }
    }

    var tip: QuickHelpTip {
        switch self {
        case .suno: .init("Отделяет и очищает вокал из Suno.", "Начните с WAV одного припева и сравните согласные с исходником.")
        case .voice: .init("Переносит тембр на лид и собирает гармонии.", "Подготовьте сухой лид и короткие сольные референсы.")
        case .align: .init("Подтягивает бэки по времени к лиду.", "Экспортируйте все дорожки из Logic с одной начальной позиции.")
        case .pitch: .init("Правит высоту и длительность отдельных нот.", "Загрузите моно WAV сухого дубля и сначала прослушайте исходник.")
        case .matcher: .init("Подбирает обработку под звук референса.", "Сравнивайте похожие фразы или участки с одинаковой плотностью.")
        case .creative: .init("Создаёт минус под хук или выделяет звук по описанию.", "Проверьте результат на коротком фрагменте перед длинным рендером.")
        }
    }
}

extension SunoRescueMode {
    var quickHelpChoice: QuickHelpChoice<Self> {
        switch self {
        case .spectral:
            .init("Suno Spectral Rescue", self, tip: .init("Разделяет лид и бэки из Suno и восстанавливает верх лида.",
                                                         "Для пропетого припева начните с полного WAV и De-Sand 12 kHz."))
        case .dryLead:
            .init("Выделение сухого лида", self, tip: .init("Готовит сухой лид для смены тембра.",
                                                      "Добавьте DeEffect, если после очистки слышны эхо или дубли."))
        case .dryRap:
            .init("Очистка рэпа и речи", self, tip: .init("MossFormer2 очищает рэп и речь.",
                                                               "Только для рэпа и речи. Протяжное пение может вырезать."))
        }
    }
}

extension SunoDeSand {
    var quickHelpChoice: QuickHelpChoice<Self> {
        switch self {
        case .standard:
            .init("12 кГц", self, tip: .init("Смягчает шипящий верх перед восстановлением.",
                                            "Начните с 12 кГц и сравните согласные и дыхание с исходником."))
        case .heavy:
            .init("8 кГц · сильнее", self, tip: .init("Сильнее срезает верх перед восстановлением.",
                                                     "Включайте 8 кГц при сильном металлическом песке Suno."))
        }
    }
}

extension VoiceLabModel {
    var quickHelpChoice: QuickHelpChoice<Self> {
        switch self {
        case .yingMusic:
            .init("YingMusic-SVC Max", self, tip: .init("Меняет тембр пропетой партии по короткому референсу.",
                                                       "Возьмите 10–25 с сухого сольного голоса. Хор с залом размажет тембр."))
        case .soulX:
            .init("SoulX-Singer Clean", self, tip: .init("Переносит тембр на чистый лид и экспортирует его на 48 кГц.",
                                                        "Дайте 10–25 с сухого сольного голоса и чистый лид без даблов."))
        case .rvc:
            .init("RVC-MLX 48k", self, tip: .init("Подставляет тембр из локального обученного голоса.",
                                                 "Возьмите .pth на 48 кГц из models/rvc_voices/. Для своего энкодера нужен манифест."))
        case .seedVC:
            .init("Seed-VC", self, tip: .init("Переносит тембр по WAV и умеет дообучаться на ваших дублях.",
                                             "Для Few-Shot соберите 60–300 с сухих записей одного исполнителя."))
        }
    }
}

extension VoiceLabChoirPreset {
    var quickHelpChoice: QuickHelpChoice<Self> {
        switch self {
        case .tightDoubles: .init("Плотные даблы", self, tip: .init("Добавляет 2–4 плотных дубля к лиду.",
                                                                  "Для рэпа начните с двух дублей и разведите их по панораме."))
        case .wideHarmonies: .init("Широкие гармонии", self, tip: .init("Строит шесть широких голосовых партий.",
                                                                     "Укажите тональность бита и проверьте гармонию под аккорды."))
        case .gospel: .init("Госпел-хор", self, tip: .init("Собирает восемь партий в духе госпела.",
                                                          "Смешайте разные сухие тембры и добавьте пространство на шине хора."))
        case .folkCossack: .init("Казачий хор", self,
                               tip: .init("Строит 6–8 партий с басовой октавой, квинтами и верхним голосом.",
                                          "Начните с 6 партий и экспортируйте сухие WAV для сведения в Logic."))
        }
    }
}

extension VocalAlignMode {
    var quickHelpChoice: QuickHelpChoice<Self> {
        switch self {
        case .textless:
            .init("Без текста · SSL-DTW", self, tip: .init("Подгоняет бэки по звуку без текста.",
                                                      "Выберите SSL-DTW без текста или для женских бэков под мужской лид."))
        case .hubert:
            .init("Английский · HubertFA", self, tip: .init("Выравнивает английское пение по произношению слов.",
                                                    "Вставьте точный английский текст, общий для обоих дублей."))
        case .mms:
            .init("Русский и английский · MMS-300M", self,
                  tip: .init("Сводит согласные и слоги по тексту на русском или английском.",
                             "Для быстрого русского рэпа выберите русский язык и вставьте общие слова."))
        }
    }
}

extension StudioPresetScope {
    var quickHelpChoice: QuickHelpChoice<Self> {
        switch self {
        case .vocal: .init("Цепочка вокала · DiffVox", self, tip: .init("Подбирает настройки цепочки под звучание вокала.",
                                                                   "Дайте сухой лид и обработанную сольную фразу с похожей подачей."))
        case .mix: .init("Мастеринг · 46 параметров", self, tip: .init("Подгоняет обработку полного микса под референс.",
                                                                           "Вырежьте сопоставимые фрагменты по 15–30 с и сверьте громкость."))
        }
    }
}

extension CreativeAIOperation {
    var quickHelpChoice: QuickHelpChoice<Self> {
        switch self {
        case .vocalToBGM:
            .init("Минус под вокал · ACE-Step 1.5", self, tip: .init("Генерирует минус под загруженный вокальный хук.",
                                                              "Загрузите до 30 с сухого WAV и задайте жанр, инструменты и настроение."))
        case .samAudio:
            .init("Поиск звука · SAM-Audio", self, tip: .init("Выделяет или убирает звук по короткому описанию.",
                                               "Назовите один слышимый звук, например hand claps."))
        }
    }
}
