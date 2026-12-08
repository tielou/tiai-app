import Foundation

/// The chat drawer's two groups, as one value.
///
/// Two server requests are needed to build this, and the reason is a missing
/// field rather than a design preference: `/chats/list` and `/chats/search`
/// answer with `ChatTitleIdResponse`, which carries id, title, timestamps,
/// snippet, `active` and `archived` — and **no `pinned`**. A row from either
/// endpoint cannot say whether it is pinned, so the app cannot split the list
/// it already has. `/chats/pinned` is the endpoint that knows, and it is
/// user-scoped, already excludes archived and internal chats, and already
/// sorts by `updated_at desc`.
///
/// `include_pinned=true` on `/chats/list` is deliberately NOT the answer, even
/// though it exists: it only drops the server's "exclude pinned" filter and
/// still returns the same field-less rows, so pinned chats would arrive
/// indistinguishable from recents — present on screen, unlabelled, and
/// impossible to unpin from. Fetching the pinned list separately is one extra
/// GET and gives the app the one thing it needs to know: which ids.
///
/// Order is the server's order, within each group. Nothing here re-sorts: the
/// drawer's recents are `updated_at desc` and the pinned list is its own
/// `updated_at desc`, and the pin toggle does not bump `updated_at` (the column
/// has no `onupdate`), so pinning something leaves the order alone. Re-sorting
/// client-side would be inventing an ordering the server does not have.
public struct ChatListSections: Codable, Equatable, Sendable {
    /// The `Pinned` group, in the order `/chats/pinned` returned it.
    public var pinned: [ChatSummary]
    /// The `Recents` group, in the order `/chats/list` returned it, with
    /// anything already in `pinned` removed.
    public var recents: [ChatSummary]

    /// The two lists as the server sent them.
    ///
    /// The dedupe is defensive rather than necessary today: `/chats/list`
    /// filters pinned rows out, so no id can be in both. If a future server
    /// starts including them (or `include_pinned` ever gets used), a chat would
    /// otherwise render twice in one drawer, and tapping the second copy would
    /// offer "Pin" on a chat that is already pinned.
    public init(pinned: [ChatSummary], recents: [ChatSummary]) {
        let ids = Set(pinned.map(\.id))
        self.pinned = pinned
        self.recents = recents.filter { !ids.contains($0.id) }
    }

    /// Ids that are pinned, for the rows whose own response had no `pinned`
    /// field — which is every row in the drawer and every search hit.
    public var pinnedIDs: Set<String> { Set(pinned.map(\.id)) }

    /// Whether a row wears the pin badge.
    ///
    /// `chat.pinned` cannot answer it on its own: it defaults to false for
    /// every row decoded off `/chats/list`, `/chats/pinned` or `/chats/search`,
    /// because none of those responses has the key. The id set is what knows.
    public func isPinned(_ chat: ChatSummary) -> Bool {
        chat.pinned || pinnedIDs.contains(chat.id)
    }

    public static let empty = ChatListSections(pinned: [], recents: [])
}
