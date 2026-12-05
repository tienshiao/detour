import XCTest
@testable import Detour

/// Typed palette input read as a URL or a search (TASK-83).
nonisolated final class AddressInputClassifierTests: XCTestCase {

    @MainActor private func url(_ input: String) -> String? {
        AddressInputClassifier.directURL(from: input)?.absoluteString
    }

    // MARK: - localhost

    @MainActor func testLocalhostNavigatesOverHTTP() {
        XCTAssertEqual(url("localhost"), "http://localhost")
        XCTAssertEqual(url("localhost:4000"), "http://localhost:4000")
        XCTAssertEqual(url("localhost:4000/path?q=a:b#frag"), "http://localhost:4000/path?q=a:b#frag")
        XCTAssertEqual(url("localhost/path"), "http://localhost/path")
        XCTAssertEqual(url("app.localhost:3000"), "http://app.localhost:3000")
        XCTAssertEqual(url("LOCALHOST:4000"), "http://LOCALHOST:4000")
    }

    // MARK: - Local files (TASK-421)

    @MainActor func testFileURLsAreTakenAsWritten() {
        XCTAssertEqual(url("file:///private/tmp/ui-review/index.html"), "file:///private/tmp/ui-review/index.html")
        XCTAssertEqual(url("  file:///Users/me/page.html#s1  "), "file:///Users/me/page.html#s1")
        XCTAssertEqual(url("FILE:///tmp/a.html"), "FILE:///tmp/a.html")
        XCTAssertEqual(url("file:///tmp/a%20b.html"), "file:///tmp/a%20b.html")
    }

    @MainActor func testFileInputWithoutAPathOrAsABarePathSearches() {
        XCTAssertNil(url("file://"))
        XCTAssertNil(url("file:"))
        XCTAssertNil(url("/private/tmp/index.html"))
        XCTAssertNil(url("file:///tmp/a b.html"), "whitespace is a search, as for any input")
    }

    // MARK: - Explicit ports

    @MainActor func testDotlessHostWithPortNavigatesOverHTTP() {
        XCTAssertEqual(url("myhost:8080"), "http://myhost:8080")
        XCTAssertEqual(url("intranet:8080/dashboard"), "http://intranet:8080/dashboard")
    }

    @MainActor func testDottedHostWithNonStandardPortNavigatesOverHTTP() {
        XCTAssertEqual(url("example.com:8443"), "http://example.com:8443")
    }

    @MainActor func testPort443KeepsHTTPS() {
        XCTAssertEqual(url("example.com:443"), "https://example.com:443")
        XCTAssertEqual(url("myhost:443"), "https://myhost:443")
    }

    @MainActor func testInvalidPortsSearch() {
        XCTAssertNil(url("localhost:0"))
        XCTAssertNil(url("myhost:65536"))
        XCTAssertNil(url("myhost:99999"))
        XCTAssertNil(url("example.com:abc"))
        XCTAssertNil(url("myhost:"))
        XCTAssertNil(url(":8080"))
    }

    // MARK: - IP literals

    @MainActor func testIPv4LiteralsNavigateOverHTTP() {
        XCTAssertEqual(url("127.0.0.1:3000"), "http://127.0.0.1:3000")
        XCTAssertEqual(url("192.168.1.10"), "http://192.168.1.10")
        XCTAssertEqual(url("10.0.0.2/admin"), "http://10.0.0.2/admin")
    }

    @MainActor func testIPv6LiteralsNavigateOverHTTP() {
        XCTAssertEqual(url("[::1]:8080"), "http://[::1]:8080")
        XCTAssertEqual(url("[::1]"), "http://[::1]")
    }

    // MARK: - Dotted hosts and explicit schemes (unchanged)

    @MainActor func testDottedHostWithoutPortDefaultsToHTTPS() {
        XCTAssertEqual(url("example.com"), "https://example.com")
        XCTAssertEqual(url("example.com/a/b?c=d:e"), "https://example.com/a/b?c=d:e")
    }

    @MainActor func testExplicitSchemesAreKept() {
        XCTAssertEqual(url("http://example.com"), "http://example.com")
        XCTAssertEqual(url("https://localhost:4000"), "https://localhost:4000")
        XCTAssertEqual(url("HTTPS://example.com"), "HTTPS://example.com")
    }

    @MainActor func testSurroundingWhitespaceIsTrimmed() {
        XCTAssertEqual(url("  localhost:4000 "), "http://localhost:4000")
    }

    // MARK: - Searches

    @MainActor func testPlainWordsAndPhrasesSearch() {
        XCTAssertNil(url("swift"))
        XCTAssertNil(url("foo bar"))
        XCTAssertNil(url("localhost 4000"))
        XCTAssertNil(url("example.com is down"))
        XCTAssertNil(url(""))
        XCTAssertNil(url("   "))
    }

    @MainActor func testColonWithoutAPortSearches() {
        XCTAssertNil(url("note:todo"))
        XCTAssertNil(url("foo:bar"))
        XCTAssertNil(url("a:b:c"))
    }

    @MainActor func testNumbersWithAColonSearch() {
        XCTAssertNil(url("10:30"))
        XCTAssertNil(url("16:9"))
    }

    // MARK: - Detour's own pages (TASK-86)

    @MainActor func testAnInternalPageIsTakenAsWritten() {
        XCTAssertEqual(url("detour://history"), "detour://history")
        XCTAssertEqual(url("detour://history/"), "detour://history/")
        XCTAssertEqual(url("detour://history/?q=swift"), "detour://history/?q=swift")
        XCTAssertEqual(url("DETOUR://History/"), "DETOUR://History/")
    }

    /// An internal host that names no page is not a URL: it goes to the search
    /// engine like any other unrecognised word, rather than opening something
    /// that does not exist.
    @MainActor func testAnUnknownInternalHostSearches() {
        XCTAssertNil(url("detour://settings"))
        XCTAssertNil(url("detour://"))
        // Not the internal scheme at all.
        XCTAssertNil(url("detour-favicon://history/"))
    }
}
