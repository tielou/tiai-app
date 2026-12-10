import Foundation

/// A row in the chat list (`GET /api/v1/chats/list`, `/search`, `/pinned`, …).
public struct ChatSummary: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var title: String
    public var updatedAt: Date
    public var createdAt: Date
    public var lastReadAt: Date?
    public var snippet: String?
    public var pinned: Bool
    public var archived: Bool
    public var folderID: String?

    enum Keys: String, CodingKey {
        case id, title, snippet, pinned, archived
        case updatedAt = "updated_at"
        case createdAt = "created_at"
        case lastReadAt = "last_read_at"
        case folderID = "folder_id"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        id = try c.decode(String.self, forKey: .id)
        title = (try? c.decode(String.self, forKey: .title)) ?? "Untitled"
        updatedAt = Date(timeIntervalSince1970: Double((try? c.decode(Int.self, forKey: .updatedAt)) ?? 0))
        createdAt = Date(timeIntervalSince1970: Double((try? c.decode(Int.self, forKey: .createdAt)) ?? 0))
        lastReadAt = (try? c.decode(Int.self, forKey: .lastReadAt)).map { Date(timeIntervalSince1970: Double($0)) }
        snippet = try? c.decode(String.self, forKey: .snippet)
        pinned = (try? c.decode(Bool.self, forKey: .pinned)) ?? false
        archived = (try? c.decode(Bool.self, forKey: .archived)) ?? false
        folderID = try? c.decode(String.self, forKey: .folderID)
    }

    /// Mirrors `init(from:)` key for key, with dates as unix seconds — see
    /// `unixSeconds` for why, and #61 for what happened when this was missing.
    /// The synthesised version wrote `updatedAt` (the property name) as seconds
    /// since 2001, which this type's own decoder does not read.
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Keys.self)
        try c.encode(id, forKey: .id)
        try c.encode(title, forKey: .title)
        try c.encode(unixSeconds(updatedAt), forKey: .updatedAt)
        try c.encode(unixSeconds(createdAt), forKey: .createdAt)
        try c.encodeIfPresent(lastReadAt.map(unixSeconds), forKey: .lastReadAt)
        try c.encodeIfPresent(snippet, forKey: .snippet)
        try c.encode(pinned, forKey: .pinned)
        try c.encode(archived, forKey: .archived)
        try c.encodeIfPresent(folderID, forKey: .folderID)
    }
}

/// A full conversation (`GET /api/v1/chats/{id}`).
///
/// `history` is the interesting part and it is a *tree*, not a list: every
/// message carries `parentId` and `childrenIds`, and `currentId` marks the
/// branch being read. Edit-and-resend and "regenerate" create siblings rather
/// than replacing anything, which is why the web UI can show "2/3" under a
/// reply. Flattening that to an array on decode throws the feature away, so
/// `ChatMessage.tree(from:currentID:)` walks it instead.
public struct ChatDetail: Codable, Equatable, Sendable {
    public var id: String
    public var title: String
    public var updatedAt: Date
    public var createdAt: Date
    public var pinned: Bool
    public var archived: Bool
    public var folderID: String?
    public var summary: String?
    public var currentMessageID: String?
    public var models: [String]
    public var tags: [String]
    public var messages: [String: ChatMessage]
    public var currentID: String?
    /// The chat's own template variables, passed back on every completion.
    public var variables: JSONValue?

    enum Keys: String, CodingKey {
        case id, title, chat, meta, pinned, archived, summary, tags
        case updatedAt = "updated_at"
        case createdAt = "created_at"
        case folderID = "folder_id"
        case currentMessageID = "current_message_id"
    }

    enum ChatKeys: String, CodingKey {
        case models, tags, history, title, variables
        case currentId
    }

    enum HistoryKeys: String, CodingKey {
        case messages
        case currentId
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        id = try c.decode(String.self, forKey: .id)
        title = (try? c.decode(String.self, forKey: .title)) ?? "Untitled"
        updatedAt = Date(timeIntervalSince1970: Double((try? c.decode(Int.self, forKey: .updatedAt)) ?? 0))
        createdAt = Date(timeIntervalSince1970: Double((try? c.decode(Int.self, forKey: .createdAt)) ?? 0))
        pinned = (try? c.decode(Bool.self, forKey: .pinned)) ?? false
        archived = (try? c.decode(Bool.self, forKey: .archived)) ?? false
        folderID = try? c.decode(String.self, forKey: .folderID)
        summary = try? c.decode(String.self, forKey: .summary)
        currentMessageID = try? c.decode(String.self, forKey: .currentMessageID)

        models = []
        tags = []
        messages = [:]
        currentID = nil

        // `chat` is a JSON blob the server treats as opaque; a server that
        // stores it as a string (older installs kept it stringified) must not
        // take the whole chat down with it.
        if let chat = try? c.nestedContainer(keyedBy: ChatKeys.self, forKey: .chat) {
            models = (try? chat.decode([String].self, forKey: .models)) ?? []
            tags = (try? chat.decode([String].self, forKey: .tags)) ?? []
            // Long-lived per-chat values the prompt template can reference. Sent
            // back untouched so a chat edited on the phone keeps the variables
            // someone set on the web.
            variables = try? chat.decode(JSONValue.self, forKey: .variables)
            if let history = try? chat.nestedContainer(keyedBy: HistoryKeys.self, forKey: .history) {
                currentID = try? history.decode(String.self, forKey: .currentId)
                messages = (try? history.decode([String: ChatMessage].self, forKey: .messages)) ?? [:]
            }
        }
        if currentID == nil { currentID = currentMessageID }
    }

    /// Mirrors `init(from:)`, including the nesting: the transcript lives in
    /// `chat.history.messages` and the decoder reads `tags` from the `chat` blob,
    /// so a flat top-level `tags` would be a key nothing reads. Without this a
    /// cached `ChatDetail` came back with zero messages and no branch pointer —
    /// the same defect as #61, one level down.
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Keys.self)
        try c.encode(id, forKey: .id)
        try c.encode(title, forKey: .title)
        try c.encode(unixSeconds(updatedAt), forKey: .updatedAt)
        try c.encode(unixSeconds(createdAt), forKey: .createdAt)
        try c.encode(pinned, forKey: .pinned)
        try c.encode(archived, forKey: .archived)
        try c.encodeIfPresent(folderID, forKey: .folderID)
        try c.encodeIfPresent(summary, forKey: .summary)
        try c.encodeIfPresent(currentMessageID, forKey: .currentMessageID)

        var chat = c.nestedContainer(keyedBy: ChatKeys.self, forKey: .chat)
        try chat.encode(models, forKey: .models)
        try chat.encode(tags, forKey: .tags)
        try chat.encodeIfPresent(variables, forKey: .variables)

        var history = chat.nestedContainer(keyedBy: HistoryKeys.self, forKey: .history)
        try history.encode(messages, forKey: .messages)
        // The same fallback the decode side applies, so the pointer leaves in the
        // place the server keeps it rather than only where the app happened to
        // copy it.
        try history.encodeIfPresent(currentID ?? currentMessageID, forKey: .currentId)
    }

    /// The branch the server considers current, oldest first.
    public var thread: [ChatMessage] {
        ChatMessage.tree(from: messages, currentID: currentID ?? currentMessageID)
    }
}

/// One message in a conversation.
///
/// Keys are camelCase here (unlike the rest of the API) because this blob is
/// the Svelte client's own document shape, mirrored by the server's
/// `chat_message` table — see `DB_TO_JSON_KEY_MAP` in
/// `open_webui/models/chat_messages.py`, which is where `model_id` → `model`
/// and `created_at` → `timestamp` come from.
public struct ChatMessage: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var role: String
    public var content: MessageContent
    public var parentID: String?
    public var childrenIDs: [String]
    public var model: String?
    public var done: Bool
    /// `done` as the server actually sent it: nil when the field was absent.
    ///
    /// `done` above defaults to true, which is the right rendering default and
    /// the wrong one for asking "is this message still being written?" — an
    /// absent field must not read as "finished".
    public var doneFlag: Bool?
    public var error: String?
    public var timestamp: Date?
    public var sources: [JSONValue]?
    public var files: [JSONValue]?
    public var embeds: [JSONValue]?
    public var statusHistory: [StatusEntry]
    public var usage: TokenUsage?
    public var meta: JSONValue?
    /// Raw `output` array as stored on the message.
    ///
    /// Kept unparsed so the message stays trivially `Codable` and nothing is lost
    /// to a schema change; `toolCalls` is the typed view of it.
    public var output: [JSONValue]

    /// Tool calls and `ask_user` questions on this message.
    ///
    /// This is the only place a parked question survives an app restart: the
    /// socket does not replay, so a question that arrived and was never answered
    /// exists only here. A client that reads deltas alone loses it and leaves the
    /// user staring at a half answer with no way to continue.
    /// Files attached to this message, as the server stores them.
    ///
    /// A picture added in the web UI lands here, and the app showed nothing at
    /// all — the bubble rendered `content` alone. The id is what the file
    /// content route wants; `url` is the same id, not a resolvable link.
    public var messageAttachments: [MessageAttachment] {
        let fromFiles = (files ?? []).compactMap { value -> MessageAttachment? in
            let inner = value["file"] ?? value
            let id = (inner["id"] ?? value["id"])?.stringValue
            guard let id, !id.isEmpty else { return nil }
            let name = (value["name"] ?? inner["filename"])?.stringValue ?? "attachment"
            let mime = (inner["meta"]?["content_type"] ?? inner["type"])?.stringValue ?? ""
            return MessageAttachment(
                id: id, name: name, isImage: Self.fileEntryIsImage(value), mimeType: mime)
        }
        // ...and a picture the sender put straight into the message, which is
        // where a vision model is actually handed its image. The app's own
        // uploads land here and carry no `files` entry at all, so reading only
        // the file list showed a message with a photo in it and no photo.
        let fromContent = contentImageURLs.compactMap { url -> MessageAttachment? in
            guard url.hasPrefix("data:") else { return nil }
            return MessageAttachment(id: url, name: "image", isImage: true, dataURL: url)
        }
        return fromFiles + fromContent
    }

    /// Whether a stored file entry is an image: its mime type says so, or its
    /// name carries an image extension.
    ///
    /// The single answer to "is this stored file a picture?" — the file chips
    /// above use it, and the image trim (#2) uses it to decide which entries of
    /// a trimmed message survive. Both sides of a rewrite must classify
    /// identically or the transcript and the server diverge.
    public static func fileEntryIsImage(_ value: JSONValue) -> Bool {
        let inner = value["file"] ?? value
        let name = (value["name"] ?? inner["filename"])?.stringValue ?? "attachment"
        let mime = (inner["meta"]?["content_type"] ?? inner["type"])?.stringValue ?? ""
        return mime.hasPrefix("image/")
            || ["png", "jpg", "jpeg", "gif", "webp", "heic", "heif"]
                .contains((name as NSString).pathExtension.lowercased())
    }

    /// `image_url` targets inside a multipart message body, in order.
    public var contentImageURLs: [String] {
        content.imageURLs
    }

    /// What this message cites, flattened to a name and an optional url.
    ///
    /// The server stores sources as `{source: {name, url}, document, metadata}`
    /// and the numbering in the text (`[^1]`) refers to this list's order, so
    /// the order is preserved rather than deduplicated.
    public var citedSources: [MessageSource] {
        (sources ?? []).compactMap { value in
            guard let object = value.objectValue else { return nil }
            let source = object["source"] ?? value
            let name = source["name"]?.stringValue ?? source["title"]?.stringValue
            guard let name, !name.isEmpty else { return nil }
            // A fetched page keeps its url on metadata[0].url and leaves
            // `source` with just name and id, so reading only source.url turns a
            // perfectly good citation into dead text.
            let metadata = object["metadata"]?.firstArrayElement
            let url = source["url"]?.stringValue
                ?? metadata?["url"]?.stringValue
                ?? (name.hasPrefix("http") ? name : nil)
            return MessageSource(id: "\(name)|\(url ?? "")", name: name, url: url)
        }
    }

    /// Tool calls and `ask_user` questions on this message.
    ///
    /// This is the only place a parked question survives an app restart: the
    /// socket does not replay, so a question that arrived and was never answered
    /// exists only here. A client that reads deltas alone loses it and leaves the
    /// user staring at a half answer with no way to continue.
    public var toolCalls: [ToolCall] { ToolCall.calls(from: output) }

    public var isUser: Bool { role == "user" }
    public var isAssistant: Bool { role == "assistant" }

    enum Keys: String, CodingKey {
        case id, role, content, model, done, error, sources, files, embeds, meta, usage, timestamp, output
        case parentID = "parentId"
        case childrenIDs = "childrenIds"
        case statusHistory = "statusHistory"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        id = try c.decode(String.self, forKey: .id)
        role = (try? c.decode(String.self, forKey: .role)) ?? "user"
        content = (try? c.decode(MessageContent.self, forKey: .content)) ?? .text("")
        parentID = try? c.decode(String.self, forKey: .parentID)
        childrenIDs = (try? c.decode([String].self, forKey: .childrenIDs)) ?? []
        model = try? c.decode(String.self, forKey: .model)
        doneFlag = try? c.decode(Bool.self, forKey: .done)
        done = doneFlag ?? true
        // `error` is `{"content": "..."}` or a bare string depending on which
        // code path wrote it.
        error =
            if let text = try? c.decode(String.self, forKey: .error) { text }
        else if let object = try? c.nestedContainer(keyedBy: ErrorKeys.self, forKey: .error) {
            try? object.decode(String.self, forKey: .content)
        } else { nil }
        timestamp = (try? c.decode(Double.self, forKey: .timestamp)).map {
            Date(timeIntervalSince1970: $0 > 1e11 ? $0 / 1000 : $0)
        }
        sources = try? c.decode([JSONValue].self, forKey: .sources)
        files = try? c.decode([JSONValue].self, forKey: .files)
        embeds = try? c.decode([JSONValue].self, forKey: .embeds)
        statusHistory = (try? c.decode([StatusEntry].self, forKey: .statusHistory)) ?? []
        usage = try? c.decode(TokenUsage.self, forKey: .usage)
        meta = try? c.decode(JSONValue.self, forKey: .meta)
        output = (try? c.decode([JSONValue].self, forKey: .output)) ?? []
    }

    /// Mirrors `init(from:)`. The synthesised encode lost `parentId` and
    /// `childrenIds` along with the timestamp, which flattened every cached
    /// transcript (`tree(from:currentID:)` fell back to chronological order) —
    /// so this is not only about dates.
    ///
    /// `done` is written from `doneFlag`, not from `done`: an absent field means
    /// "still being written" and must stay absent, and `init(from:)` guarantees
    /// `done == false` implies `doneFlag == false`, so nothing is lost the other
    /// way. `error` goes out as the bare string the decoder also accepts; the
    /// `{"content": …}` form is an input shape only, and the in-memory value has
    /// already been flattened.
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Keys.self)
        try c.encode(id, forKey: .id)
        try c.encode(role, forKey: .role)
        try c.encode(content, forKey: .content)
        try c.encodeIfPresent(parentID, forKey: .parentID)
        try c.encode(childrenIDs, forKey: .childrenIDs)
        try c.encodeIfPresent(model, forKey: .model)
        try c.encodeIfPresent(doneFlag, forKey: .done)
        try c.encodeIfPresent(error, forKey: .error)
        try c.encodeIfPresent(timestamp.map(unixSeconds), forKey: .timestamp)
        try c.encodeIfPresent(sources, forKey: .sources)
        try c.encodeIfPresent(files, forKey: .files)
        try c.encodeIfPresent(embeds, forKey: .embeds)
        try c.encode(statusHistory, forKey: .statusHistory)
        try c.encodeIfPresent(usage, forKey: .usage)
        try c.encodeIfPresent(meta, forKey: .meta)
        try c.encode(output, forKey: .output)
    }

    enum ErrorKeys: String, CodingKey { case content }

    /// Walk `parentId` from `currentID` to the root, then reverse.
    ///
    /// Falls back to chronological order when the tree is unusable (a chat
    /// whose currentId points at a deleted message), because a list that
    /// renders something is recoverable and an empty screen is not.
    public static func tree(from messages: [String: ChatMessage], currentID: String?) -> [ChatMessage] {
        guard !messages.isEmpty else { return [] }
        var path: [ChatMessage] = []
        var seen: Set<String> = []
        var cursor = currentID ?? messages.values.map { ($0.timestamp ?? .distantPast, $0) }.max { $0.0 < $1.0 }?.1.id
        while let id = cursor, let message = messages[id], !seen.contains(id) {
            seen.insert(id)
            path.append(message)
            cursor = message.parentID
        }
        if path.isEmpty {
            return messages.values.sorted { ($0.timestamp ?? .distantPast) < ($1.timestamp ?? .distantPast) }
        }
        return path.reversed()
    }
}

/// `content` is a plain string most of the time and an array of typed blocks
/// when there is multimodal content in play. Both are legal at all times, so
/// both must decode.
public enum MessageContent: Codable, Equatable, Sendable {
    case text(String)
    case blocks([JSONValue])

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let text = try? container.decode(String.self) {
            self = .text(text)
        } else if let blocks = try? container.decode([JSONValue].self) {
            self = .blocks(blocks)
        } else {
            self = .text("")
        }
    }

    /// The text to render. Block content contributes its `text` fields, which
    /// is what the transcript needs; the non-text blocks are reachable through
    /// `blocks` for whoever renders attachments.
    public var text: String {
        switch self {
        case let .text(value): value
        case let .blocks(values):
            values.compactMap { $0.objectValue?["text"]?.stringValue }.joined(separator: "\n")
        }
    }

    public var blocks: [JSONValue]? {
        if case let .blocks(values) = self { values } else { nil }
    }

    /// The `image_url` targets inside the block array, in order, whatever the
    /// scheme (`data:`, `file_id://`, http(s)). Empty for plain-text content.
    ///
    /// This is *the* extraction. `ChatMessage.contentImageURLs` and the
    /// regenerate/edit resend in `ConversationModel` both go through here, so
    /// the "same extraction" is structural and not a duplicated loop.
    public var imageURLs: [String] {
        blocks?
            .compactMap { block in
                guard block["type"]?.stringValue == "image_url" else { return nil }
                return block["image_url"]?["url"]?.stringValue
            } ?? []
    }

    public init(text: String) {
        self = .text(text)
    }

    /// Encodes back the way it arrived: a bare string, or the block array.
    /// The synthesized implementation would wrap it in `{"text": ...}`, which
    /// the server accepts and then renders as nothing.
    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case let .text(value): try container.encode(value)
        case let .blocks(values): try container.encode(values)
        }
    }
}

/// A step in the "searching the web / calling tool X" trail. Persisted by the
/// server onto the message, which is what makes it recoverable after the fact
/// even though it is *emitted* over the websocket and not over the SSE stream.
public struct StatusEntry: Codable, Equatable, Sendable {
    public var status: String
    public var done: Bool
    public var createdAt: Date?

    enum Keys: String, CodingKey {
        case status, done
        case createdAt = "created_at"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        status = (try? c.decode(String.self, forKey: .status)) ?? ""
        done = (try? c.decode(Bool.self, forKey: .done)) ?? false
        createdAt = (try? c.decode(Double.self, forKey: .createdAt)).map {
            Date(timeIntervalSince1970: $0 > 1e11 ? $0 / 1000 : $0)
        }
    }

    /// Forced by `ChatMessage`: a status trail that survives the round trip with
    /// its timestamps as nil is a trail with no ordering left.
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Keys.self)
        try c.encode(status, forKey: .status)
        try c.encode(done, forKey: .done)
        try c.encodeIfPresent(createdAt.map(unixSeconds), forKey: .createdAt)
    }
}

public struct TokenUsage: Codable, Equatable, Sendable {
    public var promptTokens: Int?
    public var completionTokens: Int?
    public var totalTokens: Int?
    /// Some gateways report time-to-first-token here; it is the number that
    /// explains "why is it silent", so it is worth surfacing in diagnostics.
    public var completionTokensPerSecond: Double?

    public init(
        promptTokens: Int?, completionTokens: Int?, totalTokens: Int?,
        completionTokensPerSecond: Double? = nil
    ) {
        self.promptTokens = promptTokens
        self.completionTokens = completionTokens
        self.totalTokens = totalTokens
        self.completionTokensPerSecond = completionTokensPerSecond
    }

    enum Keys: String, CodingKey {
        case promptTokens = "prompt_tokens"
        case completionTokens = "completion_tokens"
        case totalTokens = "total_tokens"
        case completionTokensPerSecond = "completion_tokens_per_second"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        promptTokens = try? c.decode(Int.self, forKey: .promptTokens)
        completionTokens = try? c.decode(Int.self, forKey: .completionTokens)
        totalTokens = try? c.decode(Int.self, forKey: .totalTokens)
        completionTokensPerSecond = try? c.decode(Double.self, forKey: .completionTokensPerSecond)
    }

    /// Not scope creep: `TokenUsage` is nested inside `ChatMessage`, carries the
    /// identical key mismatch, and decodes every field with `try?` — so without
    /// an encode side a cached transcript returns an all-nil usage instead of
    /// failing, which is the exact failure class of #61.
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Keys.self)
        try c.encodeIfPresent(promptTokens, forKey: .promptTokens)
        try c.encodeIfPresent(completionTokens, forKey: .completionTokens)
        try c.encodeIfPresent(totalTokens, forKey: .totalTokens)
        try c.encodeIfPresent(completionTokensPerSecond, forKey: .completionTokensPerSecond)
    }
}

/// A file attached to a message.
public struct MessageAttachment: Identifiable, Equatable, Sendable {
    public var id: String
    public var name: String
    public var isImage: Bool
    /// The stored `meta.content_type`, kept so a regenerate/edit can resend the
    /// file entry byte-for-byte instead of guessing a type the server already
    /// told us. Empty when the source record did not carry one.
    public var mimeType: String
    /// Set when the bytes travel with the message instead of being fetched by id.
    public var dataURL: String?

    public init(
        id: String, name: String, isImage: Bool, dataURL: String? = nil, mimeType: String = ""
    ) {
        self.id = id
        self.name = name
        self.isImage = isImage
        self.dataURL = dataURL
        self.mimeType = mimeType
    }
}
