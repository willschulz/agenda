import XCTest
@testable import Agenda

final class LinkAppsTests: XCTestCase {
    private func url(_ s: String) -> URL { URL(string: s)! }

    /// Nobody who hasn't added a site gets a changed link.
    func testNothingSetUpMeansTheBrowser() throws {
        let name = "LinkAppsTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        XCTAssertEqual(LinkApps.load(from: defaults), [])
        XCTAssertNil(LinkApps.match(url("https://example.com/a"), in: LinkApps.load(from: defaults)))
        XCTAssertNil(defaults.object(forKey: LinkApps.key), "reading must not store anything")
    }

    func testSavedChoicesComeBackAndRemovingTheLastLeavesNothing() throws {
        let name = "LinkAppsTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let one = LinkApp(address: "https://example.com/", app: "/Applications/One.app")
        LinkApps.save([one], to: defaults)
        XCTAssertEqual(LinkApps.load(from: defaults), [one])
        LinkApps.save([], to: defaults)
        XCTAssertNil(defaults.object(forKey: LinkApps.key))
        // Hand-edited or damaged entries are skipped.
        defaults.set([["address": "example.org", "app": "/Applications/Two.app"], ["address": "https://a.example"],
                      ["address": "file:///x", "app": "/Applications/Two.app"], ["address": "https://b.example", "app": "/bin/sh"], "x"],
                     forKey: LinkApps.key)
        XCTAssertEqual(LinkApps.load(from: defaults), [LinkApp(address: "https://example.org/", app: "/Applications/Two.app")])
    }

    func testAddresses() {
        for (typed, want) in [
            ("example.com", "https://example.com/"),
            ("  HTTPS://Example.com:443/#/page/a%2Fb ", "https://example.com/"),
            ("http://localhost:3000/docs?x=1", "http://localhost:3000/docs"),
            ("https://example.com/a%20b/", "https://example.com/a%20b/"),
        ] { XCTAssertEqual(LinkApps.normalized(typed), want) }
        for typed in ["", "   ", "two words", "file:///etc/passwd", "javascript:alert(1)", "agenda://todo/1", "https://", "https://me:secret@example.com/"] {
            XCTAssertNil(LinkApps.normalized(typed), typed)
        }
    }

    func testMatching() {
        let site = LinkApp(address: "https://example.com/", app: "/Applications/Site.app")
        let docs = LinkApp(address: "https://example.com/docs", app: "/Applications/Docs.app")
        let apps = LinkApps.adding(docs, to: [site])
        for (link, want) in [
            ("https://example.com", site), ("https://EXAMPLE.com:443/#/p/a%2Fb", site), ("https://example.com/docsx", site),
            ("https://example.com/docs", docs), ("https://example.com/docs/1?x=2#y", docs),
            ("https://example.com/docs/../admin", site), ("https://example.com/x/../docs/1", docs),
        ] { XCTAssertEqual(LinkApps.match(url(link), in: apps), want, link) }
        for link in ["http://example.com/", "https://example.com:8443/", "https://example.com.evil.test/", "https://sub.example.com/",
                     "https://example.com@evil.test/", "https://evil.test/?example.com", "https://evil.test/?u=https://example.com/",
                     "https://evil.test/example.com/", "https://evil.test/#https://example.com/", "https://evil.test:443@example.com.evil.test/",
                     "mailto:a@example.com", "file:///example.com/", "javascript://example.com/%0Aalert(1)", "example://example.com/"] {
            XCTAssertNil(LinkApps.match(url(link), in: apps), link)
        }
    }

    func testAddingAgainReplacesTheChoice() {
        let old = LinkApp(address: "https://example.com/", app: "/Applications/Old.app")
        let new = LinkApp(address: "https://example.com/", app: "/Applications/New.app")
        XCTAssertEqual(LinkApps.adding(new, to: [old]), [new])
    }
}
