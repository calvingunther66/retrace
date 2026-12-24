import XCTest
@testable import Search

/// Realistic bundle IDs, hosts and URLs for the cloud-upload denylist and URL scrubbing.
final class CloudIndexingPolicyTests: XCTestCase {

    // MARK: - Denylist

    func testPasswordManagersAreDeniedByBundleID() {
        for bundleID in ["com.1password.1password", "com.agilebits.onepassword7", "com.bitwarden.desktop",
                         "com.lastpass.LastPass", "org.keepassxc.keepassxc", "com.apple.Passwords", "com.apple.keychainaccess"] {
            XCTAssertNotNil(CloudIndexingPolicy.denial(bundleID: bundleID, browserURL: nil), bundleID)
        }
        // A future helper bundle is still caught by name fragment.
        XCTAssertEqual(CloudIndexingPolicy.denial(bundleID: "com.1password.1password-launcher", browserURL: nil), .app("1password"))
    }

    func testWebVaultsAreDeniedByHostIncludingSubdomainsAndMissingScheme() {
        XCTAssertEqual(CloudIndexingPolicy.denial(bundleID: "com.google.Chrome", browserURL: "https://vault.bitwarden.com/#/vault"), .host("bitwarden.com"))
        XCTAssertEqual(CloudIndexingPolicy.denial(bundleID: "com.apple.Safari", browserURL: "https://my.1password.com/vaults/all/allitems"), .host("1password.com"))
        XCTAssertEqual(CloudIndexingPolicy.denial(bundleID: "com.apple.Safari", browserURL: "lastpass.com/?ac=1"), .host("lastpass.com"))
        XCTAssertEqual(CloudIndexingPolicy.denial(bundleID: "com.google.Chrome", browserURL: "https://user:secret@passwords.google.com:443/"), .host("passwords.google.com"))
    }

    func testOrdinarySitesAndAppsAreNotDenied() {
        XCTAssertNil(CloudIndexingPolicy.denial(bundleID: "com.google.Chrome", browserURL: "https://github.com/haseab/retrace/pull/16?diff=split"))
        XCTAssertNil(CloudIndexingPolicy.denial(bundleID: "com.apple.dt.Xcode", browserURL: nil))
        XCTAssertNil(CloudIndexingPolicy.denial(bundleID: nil, browserURL: nil))
        // Look-alike hosts must not match by suffix alone.
        XCTAssertNil(CloudIndexingPolicy.denial(bundleID: "com.google.Chrome", browserURL: "https://notbitwarden.com/"))
        XCTAssertNil(CloudIndexingPolicy.denial(bundleID: "com.google.Chrome", browserURL: "https://evil.example/?next=vault.bitwarden.com"))
    }

    // MARK: - URL scrubbing

    func testQueryFragmentAndCredentialsAreStrippedFromBrowserURLs() {
        XCTAssertEqual(
            CloudIndexingPolicy.scrubURLField("https://accounts.example.com/oauth/callback?code=4%2F0AfJ&state=xyz#id_token=eyJhbGciOi"),
            "https://accounts.example.com/oauth/callback"
        )
        XCTAssertEqual(
            CloudIndexingPolicy.scrubURLField("https://deploy:ghp_secret@git.example.com/org/repo.git?ref=main"),
            "https://git.example.com/org/repo.git"
        )
        XCTAssertEqual(CloudIndexingPolicy.scrubURLField("github.com/org/repo?tab=readme#top"), "github.com/org/repo")
        XCTAssertEqual(CloudIndexingPolicy.scrubURLField("https://news.ycombinator.com/item"), "https://news.ycombinator.com/item")
    }

    func testURLsInsideWindowTitlesAndProseAreScrubbedAndSurroundingTextKept() {
        let title = "Reset password - https://app.example.com/reset?token=abc123&uid=9 (Chrome)"
        XCTAssertEqual(CloudIndexingPolicy.scrubURLs(in: title), "Reset password - https://app.example.com/reset (Chrome)")

        let prose = "Open https://a.example/x?y=1, then https://b.example/p#frag. Done"
        XCTAssertEqual(CloudIndexingPolicy.scrubURLs(in: prose), "Open https://a.example/x, then https://b.example/p. Done")

        XCTAssertEqual(CloudIndexingPolicy.scrubURLs(in: "Q3 budget? maybe #draft"), "Q3 budget? maybe #draft", "Non-URL punctuation is untouched")
    }

    func testScrubbingIsIdempotent() {
        let once = CloudIndexingPolicy.scrubURLs(in: "https://u:p@h.example/a/b?c=d#e and file:///Users/me/Doc.pdf#page=3")
        XCTAssertEqual(once, "https://h.example/a/b and file:///Users/me/Doc.pdf")
        XCTAssertEqual(CloudIndexingPolicy.scrubURLs(in: once), once)
    }
}
