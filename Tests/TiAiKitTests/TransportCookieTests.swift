import Foundation
import Testing

@testable import TiAiKit

/// The API session must not speak cookies.
///
/// Open WebUI added a CSRF middleware that answers a non-GET with
/// `403 Invalid request origin` when the request carries its `token` cookie
/// without browser headers (`sec-fetch-*`, `Origin`, `Referer`). A native
/// client is exactly that shape: URLSession stores the cookie a sign-in
/// response sets — and `OAuthWebView` inserts one on purpose for MCP sign-in —
/// while the app authorises with a bearer token and sends none of those headers.
///
/// The failure was lopsided in a way that reads like a network problem: GETs are
/// exempt, so the chat list loads and every write (sign-in, sending a message,
/// pinning, deleting) is refused. Pinned here because the fix is one line of
/// session configuration that a later "why is this here" cleanup could remove.
@Test("the API session neither sends nor stores cookies")
func apiSessionDoesNotSendCookies() {
    let config = URLSessionTransport.makeSession().configuration
    #expect(config.httpShouldSetCookies == false)
    #expect(config.httpCookieAcceptPolicy == .never)
}

/// The rest of the session's deliberate choices, so editing one does not
/// silently undo another.
@Test("the API session keeps its other guarantees")
func apiSessionKeepsItsOtherGuarantees() {
    let config = URLSessionTransport.makeSession().configuration
    // Streaming runs are bounded by Stop, not by a timeout.
    #expect(config.timeoutIntervalForRequest == 0)
    #expect(config.urlCache == nil)
    #expect(config.requestCachePolicy == .reloadIgnoringLocalCacheData)
}
