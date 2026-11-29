import Foundation

struct TelegramBeatUpdate: Decodable, Sendable {
    let id: Int64
    private let channelPost: ChannelPost?

    private enum CodingKeys: String, CodingKey {
        case id = "update_id"
        case channelPost = "channel_post"
    }

    private struct ChannelPost: Decodable, Sendable {
        struct Chat: Decodable, Sendable {
            let id: Int64
            let type: String
        }

        let messageID: Int64
        let chat: Chat
        let audio: Media?
        let document: Media?

        enum CodingKeys: String, CodingKey {
            case messageID = "message_id"
            case chat, audio, document
        }
    }

    private struct Media: Decodable, Sendable {
        let fileID: String
        let fileName: String?
        let mimeType: String?
        let size: Int64?

        enum CodingKeys: String, CodingKey {
            case fileID = "file_id"
            case fileName = "file_name"
            case mimeType = "mime_type"
            case size = "file_size"
        }

        var isEligibleMP3: Bool {
            guard !fileID.isEmpty, size.map({ (1...TelegramBeatFile.maximumSize).contains($0) }) ?? true else {
                return false
            }
            let ext = fileName.map { ($0 as NSString).pathExtension.lowercased() } ?? ""
            switch mimeType?.lowercased() {
            case "audio/mpeg", "audio/mp3", "audio/x-mp3": return ext.isEmpty || ext == "mp3"
            case nil, "", "application/octet-stream": return ext == "mp3"
            default: return false
            }
        }
    }

    func beat(in channelID: Int64) -> TelegramBeatFile? {
        guard let post = channelPost, post.chat.id == channelID, post.chat.type == "channel",
              post.messageID > 0, let media = post.audio ?? post.document, media.isEligibleMP3
        else { return nil }
        return TelegramBeatFile(
            messageID: post.messageID, fileID: media.fileID, fileName: media.fileName, size: media.size)
    }
}

struct TelegramBeatFile: Sendable {
    // The hosted Bot API enforces MAX_DOWNLOAD_FILE_SIZE = 20 << 20.
    static let maximumSize: Int64 = 20 * 1_024 * 1_024

    let messageID: Int64
    let fileID: String
    let fileName: String?
    let size: Int64?

    func destinationName(channelID: Int64) -> String {
        let invalid = CharacterSet(charactersIn: "/\\:").union(.controlCharacters)
        let stem = ((fileName ?? "") as NSString).deletingPathExtension
        let cleaned = stem.components(separatedBy: invalid).joined(separator: "_")
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        let name = String(decoding: cleaned.utf8.prefix(150), as: UTF8.self)
        return "\(name.isEmpty ? "Beat" : name) [\(channelID)-\(messageID)].mp3"
    }
}
