import AppKit
import StudioMLBridge
import StudioQuickHelp
import SwiftUI

struct SSDManagerView: View {
    let model: StudioHubModel
    @State private var lastRoot: URL?
    @State private var snapshot: SSDStorageInventory?
    @State private var namProfiles: [URL] = []
    @State private var scanError: StudioNotice?
    @State private var finderNotice: StudioNotice?
    @State private var refresh = 0
    @State private var scanning = false

    private var inventory: SSDStorageInventory? { lastRoot == model.ssdRoot ? snapshot : nil }

    var body: some View {
        let protectedFolder = model.hasConfiguredFolderInTemp
        Section("Модели и кэш на SSD") {
            HStack(alignment: .top, spacing: 16) {
                ForEach(SSDStorageInventory.Folder.allCases, id: \.self) { folder in
                    usage(folder)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                Button("Обновить данные SSD", systemImage: "arrow.clockwise") { refresh += 1 }
                    .labelStyle(.iconOnly)
                    .disabled(scanning || model.isCleaningSSDCache)
                    .quickHelp("Заново считает место и ищет локальные модели.",
                               "Обновите список после копирования моделей или результатов в Finder.")
            }
            if scanning && inventory == nil && model.ssdRoot != nil {
                ProgressView("Считаем объём папок…").controlSize(.small)
            }
            if let scanError {
                NoticeLabel(notice: scanError)
            }
            DisclosureGroup("Голоса RVC (.pth) · \(inventory?.rvcVoices.count ?? 0)") {
                if model.ssdRoot == nil {
                    Text("Подключите SSD, чтобы увидеть локальные голоса.").foregroundStyle(.secondary)
                } else if let inventory {
                    if inventory.rvcVoices.isEmpty {
                        Text("Поместите совместимый .pth на 48 кГц в models/rvc_voices/.")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(inventory.rvcVoices, id: \.self) { file in
                        asset(file, path: inventory.rvcVoicesDirectory.flatMap { StudioFolder.relativePath(of: file, in: $0) })
                    }
                }
            }
            .quickHelp("Показывает локальные голоса RVC.", "Для голоса с нестандартным энкодером добавьте manifest.json.")

            DisclosureGroup("Профили NAM (.nam) · \(namProfiles.count + (inventory?.namProfiles.count ?? 0))") {
                if namProfiles.isEmpty && inventory?.namProfiles.isEmpty != false {
                    Text("Импортируйте .nam через AUv3 Vocal Strip или добавьте модель на SSD.")
                        .foregroundStyle(.secondary)
                }
                ForEach(namProfiles, id: \.self) { file in
                    asset(file, path: "AUv3 / \(file.lastPathComponent)")
                }
                ForEach(inventory?.namProfiles ?? [], id: \.self) { file in
                    asset(file, path: model.ssdRoot.flatMap { StudioFolder.relativePath(of: file, in: $0) })
                }
            }
            .quickHelp("Показывает сохранённые профили насыщения .nam.",
                       "Импортируйте поддерживаемый A1/A2 в Vocal Strip и сравните на равной громкости.")

            HStack {
                openFolder("Папка голосов RVC", inventory?.rvcVoicesDirectory,
                           tip: .init("Открывает models/rvc_voices/ в Finder.", "Храните голос с манифестом в отдельной папке."))
                openFolder("Папка результатов", inventory?.folders[.outputs]?.directory,
                           tip: .init("Открывает outputs/ в Finder.", "Результаты Vocal & Mix Lab находятся в outputs/v3/."))
                Spacer()
                Button("Очистить кэш (tmp/)", systemImage: "trash", action: model.cleanSSDTempCache)
                    .disabled(model.renderInProgress || model.isCleaningSSDCache ||
                              inventory?.folders[.temp] == nil || protectedFolder)
                    .quickHelp("Очищает временные файлы StudioHub на SSD.",
                               model.renderInProgress
                                   ? "Дождитесь окончания рендера, включая подготовку и отмену."
                                   : "Очищайте после сессии, если нужно освободить место на SSD.")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

            if model.isCleaningSSDCache {
                ProgressView("Очищаем tmp/…").controlSize(.small)
            } else if protectedFolder {
                Label("В tmp/ находится настроенная папка студии. Перенесите её перед очисткой.",
                      systemImage: "lock")
                    .font(.callout).foregroundStyle(.secondary)
            } else if let notice = finderNotice ?? model.cacheNotice {
                NoticeLabel(notice: notice)
            }
        }
        .task(id: ScanRequest(root: model.ssdRoot, refresh: refresh, visible: model.tab == .settings,
                              busy: model.renderInProgress, cleaning: model.isCleaningSSDCache,
                              importingNAM: model.vocalStrip.isImporting)) { await scan() }
    }

    private struct ScanRequest: Equatable {
        let root: URL?
        let refresh: Int
        let visible: Bool
        let busy: Bool
        let cleaning: Bool
        let importingNAM: Bool
    }

    private func scan() async {
        guard model.tab == .settings, !model.isCleaningSSDCache else {
            scanning = false
            return
        }
        let root = model.ssdRoot
        scanning = true
        finderNotice = nil
        scanError = nil
        let scan = Task.detached(priority: .utility) {
            let disk = Result { try root.map(SSDStorageInventory.read(root:)) }
            let auv3 = Result { try VocalStripSettings.savedNAMProfiles() }
            return (disk, auv3)
        }
        let (disk, auv3) = await withTaskCancellationHandler { await scan.value } onCancel: { scan.cancel() }
        guard !Task.isCancelled else { return }
        lastRoot = root
        scanning = false
        snapshot = (try? disk.get()) ?? nil
        namProfiles = (try? auv3.get()) ?? []
        if case .failure(let error) = disk {
            scanError = .init(text: "Не удалось прочитать папки на SSD.", isError: true, details: error.localizedDescription)
        } else if case .failure(let error) = auv3 {
            scanError = .init(text: "Не удалось прочитать сохранённые профили NAM.", isError: true, details: error.localizedDescription)
        }
    }

    private func usage(_ folder: SSDStorageInventory.Folder) -> some View {
        let issue = inventory?.issues[folder]
        let value: String
        if let bytes = inventory?.folders[folder]?.bytes {
            let formatter = ByteCountFormatter()
            formatter.countStyle = .file
            formatter.allowsNonnumericFormatting = false
            value = formatter.string(fromByteCount: bytes)
        } else if issue != nil || scanError != nil && inventory == nil {
            value = "Недоступно"
        } else if inventory != nil {
            value = "Нет папки"
        } else {
            value = "—"
        }
        return VStack(alignment: .leading, spacing: 3) {
            Text("\(folder.rawValue)/").font(.callout.weight(.medium))
            Text(value).font(.callout.monospacedDigit()).foregroundStyle(.secondary)
        }
        .quickHelp("Показывает место, занятое файлами в \(folder.rawValue)/.",
                   "Обновите после изменений на SSD.", detail: issue)
    }

    private func asset(_ file: URL, path: String?) -> some View {
        Text(path ?? file.lastPathComponent)
            .lineLimit(1)
            .truncationMode(.middle)
            .textSelection(.enabled)
            .help(file.path)
    }

    private func openFolder(_ title: String, _ folder: URL?, tip: QuickHelpTip) -> some View {
        Button(title, systemImage: "folder") {
            guard let folder else { return }
            finderNotice = NSWorkspace.shared.open(folder) ? nil :
                StudioNotice(text: "Не удалось открыть папку \(folder.lastPathComponent) в Finder.", isError: true)
        }
        .disabled(folder == nil)
        .quickHelp(tip)
    }
}
