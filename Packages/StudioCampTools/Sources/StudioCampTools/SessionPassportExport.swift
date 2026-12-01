import Foundation

struct SessionPassportExport {
    static let folderName = "SessionPassport"
    static let screenshotName = "chain.png"
    static let lyricsName = "lyrics.txt"
    private static let manifestName = "passport.json"
    private static let readmeName = "README.md"
    private static let reservedNames = Set([manifestName, readmeName, screenshotName, lyricsName].map { $0.lowercased() })

    private let folder: URL
    private let staging: URL
    private let backup: URL
    private let files = FileManager.default

    init(projectFolder: URL) {
        let token = UUID().uuidString
        folder = projectFolder.appending(path: Self.folderName, directoryHint: .isDirectory)
        staging = projectFolder.appending(path: ".SessionPassport-stage-\(token)", directoryHint: .isDirectory)
        backup = projectFolder.appending(path: ".SessionPassport-backup-\(token)", directoryHint: .isDirectory)
    }

    /// Replaces the whole card so its JSON and attachments always describe the same take.
    func publish(_ passport: SessionPassport, manifest: Data, assets: SessionPassportAssets) throws -> Bool {
        let existing = try hasExistingExport()
        try files.createDirectory(at: staging, withIntermediateDirectories: false)
        var removeStaging = true
        defer { if removeStaging { try? files.removeItem(at: staging) } }
        if existing { try preserveOtherFiles() }
        try manifest.write(to: staging.appending(path: Self.manifestName))
        try readme(for: passport).write(to: staging.appending(path: Self.readmeName), atomically: false, encoding: .utf8)
        try assets.screenshotPNG?.write(to: staging.appending(path: Self.screenshotName))
        try assets.lyricsText?.write(to: staging.appending(path: Self.lyricsName), atomically: false, encoding: .utf8)

        if existing {
            do {
                _ = try files.replaceItemAt(
                    folder, withItemAt: staging, backupItemName: backup.lastPathComponent,
                    options: [.usingNewMetadataOnly, .withoutDeletingBackupItem]
                )
            } catch {
                if let original = (error as NSError).userInfo["NSFileOriginalItemLocationKey"] as? URL,
                   original.standardizedFileURL.path != folder.path {
                    removeStaging = original.standardizedFileURL.path != staging.path
                    try restore(from: original)
                    removeBackup()
                } else if !files.fileExists(atPath: folder.path), files.fileExists(atPath: backup.path) {
                    try restore(from: backup)
                }
                throw error
            }
        } else {
            try files.moveItem(at: staging, to: folder)
        }
        return existing
    }

    func restorePreviousExport(replacedExisting: Bool) throws {
        if replacedExisting {
            try restore(from: backup)
        } else {
            try files.removeItem(at: folder)
        }
    }

    func removeBackup() { try? files.removeItem(at: backup) }

    private func restore(from original: URL) throws {
        do {
            if files.fileExists(atPath: folder.path) {
                _ = try files.replaceItemAt(folder, withItemAt: original, backupItemName: nil, options: .usingNewMetadataOnly)
            } else {
                try files.moveItem(at: original, to: folder)
            }
        } catch {
            throw SessionPassportStoreError.restoreFailed(original.path)
        }
    }

    private func preserveOtherFiles() throws {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey]
        let manifest = folder.appending(path: Self.manifestName)
        let existingPassport: SessionPassport?
        if let values = try? manifest.resourceValues(forKeys: keys), values.isRegularFile == true, values.isSymbolicLink != true {
            existingPassport = try? JSONDecoder().decode(SessionPassport.self, from: Data(contentsOf: manifest))
        } else {
            existingPassport = nil
        }
        let owned = [Self.manifestName, Self.readmeName, existingPassport?.screenshotFilename, existingPassport?.linkedLyricsFilename]
        for item in try files.contentsOfDirectory(at: folder, includingPropertiesForKeys: Array(keys)) {
            let name = item.lastPathComponent
            if Self.reservedNames.contains(name.lowercased()) {
                let values = try item.resourceValues(forKeys: keys)
                guard existingPassport != nil, owned.contains(name), values.isRegularFile == true, values.isSymbolicLink != true else {
                    throw SessionPassportStoreError.exportLocationOccupied
                }
            } else {
                try files.copyItem(at: item, to: staging.appending(path: name))
            }
        }
    }

    private func hasExistingExport() throws -> Bool {
        do {
            let values = try folder.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard values.isDirectory == true, values.isSymbolicLink != true else {
                throw SessionPassportStoreError.exportLocationOccupied
            }
            return true
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return false
        }
    }

    private func readme(for passport: SessionPassport) -> String {
        var lines = [
            "# \(markdownInline(passport.trackTitle))",
            "",
            "- **Дата сохранения** \(passport.createdAt.formatted(.iso8601))",
        ]
        if let key = passport.key { lines.append("- **Тональность (Key)** \(markdownInline(key))") }
        let number = FloatingPointFormatStyle<Double>.number.locale(Locale(identifier: "en_US_POSIX")).grouping(.never)
        if let bpm = passport.bpm { lines.append("- **Темп** \(bpm.formatted(number)) BPM") }
        if let rate = passport.sampleRate { lines.append("- **Частота дискретизации** \(rate.formatted(number)) Гц") }
        if !passport.micModel.isEmpty { lines.append("- **Микрофон** \(markdownInline(passport.micModel))") }
        if !passport.preampGain.isEmpty { lines.append("- **Гейн предусилителя** \(markdownInline(passport.preampGain))") }

        for (heading, notes) in [
            ("Цепочка UAD", passport.uadChainNotes),
            ("Цепочка в DAW", passport.dawChainNotes),
            ("Заметки по сдаче", passport.deliveryNotes),
        ] where !notes.isEmpty {
            lines += ["", "## \(heading)", "", notes]
        }
        if let lyrics = passport.linkedLyricsFilename { lines += ["", "[Текст сессии](\(lyrics))"] }
        if let screenshot = passport.screenshotFilename { lines += ["", "![Снимок цепочки плагинов](\(screenshot))"] }
        return lines.joined(separator: "\n") + "\n"
    }

    private func markdownInline(_ text: String) -> String {
        let special = "\\`*_{}[]<>&#!|~"
        let line = text.components(separatedBy: .newlines).joined(separator: " ")
        return line.map { special.contains($0) ? "\\\($0)" : String($0) }.joined()
    }
}
