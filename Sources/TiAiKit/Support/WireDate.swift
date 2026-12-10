import Foundation

/// The one date format every decoder in this package already accepts.
///
/// Several models hand-write `init(from:)` against a keys enum named `Keys`, and
/// `Codable`'s synthesis only honours one named `CodingKeys` — so their
/// synthesised `encode(to:)` wrote Swift property names with the default `Date`
/// strategy, a third format nothing reads back (#61). The fix is an encode side
/// that mirrors each `init(from:)`, and the value it writes is unix seconds,
/// because that is what the decoders were built for:
///
/// * `ChatSummary` / `ChatDetail` decode `Int` directly — exact match.
/// * `ChatMessage.timestamp` and `StatusEntry.createdAt` decode `Double` with a
///   `> 1e11` milliseconds heuristic; unix seconds pass straight through. That
///   boundary only misroutes a date after roughly year 5138, so the heuristic
///   needs no change and must not get one.
/// * `Note`'s magnitude helper routes `< 1e11` to seconds — correct, and its
///   `raw > 0` guard turns a pre-1970 date into `.now`, which is unreachable for
///   anything the server writes.
///
/// Sub-second precision is truncated on purpose: the server's dates are whole
/// seconds and the UI shows minute-granularity ages, so keeping the fraction
/// would buy nothing and put a `Double` back on a wire that reads `Int`.
func unixSeconds(_ date: Date) -> Int {
    Int(date.timeIntervalSince1970)
}
