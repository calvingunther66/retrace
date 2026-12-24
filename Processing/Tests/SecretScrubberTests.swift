import XCTest
import Foundation
import CoreGraphics
import Shared
@testable import Processing

/// Fixtures are shaped like what Vision returns for terminal / editor / browser captures (one
/// string per OCR line). Token-shaped strings are assembled at runtime from fragments so the
/// source never contains a complete credential-looking literal (secret scanners flag those).
final class SecretScrubberTests: XCTestCase {
    private func join(_ parts: String...) -> String { parts.joined() }

    private var stripeKey: String { join("sk_", "live_", "4eC39HqLyjWDarjtT1zdp7dc") }
    private var githubToken: String { join("gh", "p_", "16C7e42F292c6912E7710c838347Ae178B4a") }
    private var slackToken: String { join("xo", "xb-", "263094782091-739420178452-AbCdEfGhIjKlMnOpQrStUvWx") }
    private var jwt: String {
        join(
            "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9", ".",
            "eyJzdWIiOiIxMjM0NTY3ODkwIiwibmFtZSI6IkpvaG4gRG9lIiwiaWF0IjoxNTE2MjM5MDIyfQ", ".",
            "SflKxwRJSMeKKF2QT4fwpMeJf36POk6yJV_adQssw5c"
        )
    }
    private var openAIKey: String { join("sk-", "proj-", "Zt9Qw2Lm8Xv4Rb7Nc1Hd5Jf3Kg6Sp0Ya") }
    private var anthropicKey: String { join("sk-", "ant-", "api03-", "Xk29Lm4Qw8Zt1Rb6Nc3Hd7Jf5Kg0SpYa") }

    private func scrubbed(_ line: String) -> String? { SecretScrubber.scrub(line: line)?.text }

    // MARK: - Detection on realistic OCR lines

    func testTerminalSessionWithCredentialsIsScrubbedAndSurroundingTextSurvives() {
        let lines = [
            "calvin@mbp ~/work/api % cat .env",
            "AWS_ACCESS_KEY_ID=AKIAIOSFODNN7EXAMPLE",
            "AWS_SECRET_ACCESS_KEY=wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY",
            "DATABASE_URL=postgres://app_user:Tr0ub4dor&3xK@db.internal.example.com:5432/orders",
            "GITHUB_TOKEN=\(githubToken)",
            "STRIPE_SECRET=\(stripeKey)",
            "SLACK_BOT=\(slackToken)",
            "calvin@mbp ~/work/api % "
        ]
        let result = SecretScrubber.scrub(lines)

        XCTAssertEqual(result.replacements[1], "AWS_ACCESS_KEY_ID=[REDACTED:aws_key]")
        XCTAssertEqual(result.replacements[2], "AWS_SECRET_ACCESS_KEY=[REDACTED:secret]")
        XCTAssertEqual(result.replacements[3], "DATABASE_URL=[REDACTED:conn_string]")
        XCTAssertEqual(result.replacements[4], "GITHUB_TOKEN=[REDACTED:github_token]")
        XCTAssertEqual(result.replacements[5], "STRIPE_SECRET=[REDACTED:stripe_key]")
        XCTAssertEqual(result.replacements[6], "SLACK_BOT=[REDACTED:slack_token]")
        XCTAssertNil(result.replacements[0], "prompt lines must be untouched")
        XCTAssertNil(result.replacements[7])
        XCTAssertEqual(result.labelCounts["aws_key"], 1)
        XCTAssertEqual(result.labelCounts["conn_string"], 1)
    }

    func testJWTAndBearerHeaderInBrowserDevTools() {
        let lines = [
            "Request Headers",
            "Authorization: Bearer \(jwt)",
            "Cookie: session=\(jwt); theme=dark"
        ]
        let result = SecretScrubber.scrub(lines)
        XCTAssertEqual(result.replacements[1], "Authorization: Bearer [REDACTED:jwt]")
        XCTAssertEqual(result.replacements[2], "Cookie: session=[REDACTED:jwt]; theme=dark")
        XCTAssertEqual(result.labelCounts["jwt"], 2)
    }

    func testOpenAIAndAnthropicStyleKeysAndLabelledValuesWithOCRSpacing() {
        XCTAssertEqual(
            scrubbed("export OPENAI_API_KEY=\(openAIKey)"),
            "export OPENAI_API_KEY=[REDACTED:api_key]"
        )
        XCTAssertEqual(
            scrubbed("ANTHROPIC key: \(anthropicKey)"),
            "ANTHROPIC key: [REDACTED:api_key]"
        )
        // OCR often inserts spaces around separators and quotes.
        XCTAssertEqual(
            scrubbed("  \"client_secret\" :  \"a8Fk29xLq0ZpWm3VbN7cRt5Yh1Gd\","),
            "  \"client_secret\" :  \"[REDACTED:secret]\","
        )
        XCTAssertEqual(
            scrubbed("DB_PASSWORD = correct-horse-battery-staple"),
            "DB_PASSWORD = [REDACTED:secret]"
        )
    }

    func testPEMPrivateKeySpreadAcrossOCRRegionsIsCollapsed() {
        let lines = [
            "~/.ssh/id_ed25519",
            "-----BEGIN OPENSSH PRIVATE KEY-----",
            "b3BlbnNzaC1rZXktdjEAAAAABG5vbmUAAAAEbm9uZQAAAAAAAAABAAAAMwAAAAtzc2gtZW",
            "QyNTUxOQAAACD3j4kz0yq1uG8kq8VwC0Gk0pYQ0hZ8y3H0l0Jp1kF3LwAAAJgq9n0kKvZ9",
            "-----END OPENSSH PRIVATE KEY-----",
            "$ ssh-add -l"
        ]
        let result = SecretScrubber.scrub(lines)

        XCTAssertEqual(result.replacements[1], "[REDACTED:pem]")
        for index in 2...4 {
            let replaced = try! XCTUnwrap(result.replacements[index])
            XCTAssertEqual(replaced.count, lines[index].count, "continuation lines keep their length")
            XCTAssertTrue(replaced.allSatisfy { $0 == " " })
        }
        XCTAssertNil(result.replacements[0])
        XCTAssertNil(result.replacements[5])
        XCTAssertEqual(result.labelCounts["pem"], 1)
    }

    func testPEMWithOffscreenEndStopsAtFirstNonKeyLine() {
        let lines = [
            "-----BEGIN RSA PRIVATE KEY-----",
            "MIIEpAIBAAKCAQEA3Tz2mr7SZiAMfQyuvBjM9Oi8w1b4Wq9Jt0gH5qvQ2YxK7pL",
            "kQ9c8H1u2Zp0mXw5Vb3Nn6Rt4Ya7Sd9Fg2Hj5Kl8Mn0Bv3Cx6Zq1Wd4Er7Ty0U",
            "Terminal ready"
        ]
        let result = SecretScrubber.scrub(lines)
        XCTAssertEqual(result.replacements[0], "[REDACTED:pem]")
        XCTAssertNotNil(result.replacements[1])
        XCTAssertNotNil(result.replacements[2])
        XCTAssertNil(result.replacements[3])
    }

    func testPublicKeyBlockIsNotTreatedAsASecret() {
        let lines = [
            "-----BEGIN PUBLIC KEY-----",
            "MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEx9o1Yb3m5Wq7Zt2Lp8Kd0Hf4Ns6Vc1R",
            "-----END PUBLIC KEY-----"
        ]
        XCTAssertTrue(SecretScrubber.scrub(lines).isEmpty)
    }

    // MARK: - Payment cards

    func testLuhnValidCardsAreRedactedAcrossCommonFormats() {
        XCTAssertEqual(scrubbed("Card number 4111 1111 1111 1111 exp 12/29"), "Card number [REDACTED:card] exp 12/29")
        XCTAssertEqual(scrubbed("5555-5555-5555-4444"), "[REDACTED:card]")
        XCTAssertEqual(scrubbed("Amex: 3782 822463 10005"), "Amex: [REDACTED:card]")
        XCTAssertEqual(scrubbed("pan=6011111111111117;"), "pan=[REDACTED:card];")
    }

    func testCardLookalikesAreNotRedacted() {
        let lookalikes = [
            "ISBN 978-3-16-148410-0",                // ISBN-13, Luhn irrelevant: 978 prefix
            "ISBN-13: 9780306406157",
            "Barcode 4006381333931",                 // valid EAN-13 starting with 4
            "Ref 1697385600000",                     // epoch milliseconds
            "Order 20231015123456789",               // 17-digit numeric id
            "Call +1 (415) 555-0132",
            "4111 1111 1111 1112",                   // right shape, bad checksum (OCR misread)
            "Build 2024-10-15 12:00:00",
            "Total 1,234,567,890,123"
        ]
        for line in lookalikes {
            XCTAssertNil(SecretScrubber.scrub(line: line), "false positive on: \(line)")
        }
    }

    // MARK: - False positives for secrets

    func testVersionsHashesUUIDsAndPlaceholdersAreLeftAlone() {
        let benign = [
            "Retrace 2.14.1 (build 20231015) git 9fceb02d0ae598e95dc970b74767f19372d61af8",
            "request 550e8400-e29b-41d4-a716-446655440000 completed in 41ms",
            "commit a3f5c9e Merge branch 'main' into feat/ui-snapshot-gallery-footer-cleanup",
            "sha256: e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",
            "color: #1a2b3c4d5e6f;",
            "password: ••••••••",
            "password: ********",
            "api_key = process.env.API_KEY",
            "token = <your-token-here>",
            "secret: ${SECRET_FROM_VAULT}",
            "tokens: 1,024 used",
            "password=getenv(\"DB_PASSWORD\")",
            "pip install scikit-learn-extra-pipeline-for-text-classification-v2",
            "Authorization: Bearer token",
            "token: 3"
        ]
        for line in benign {
            XCTAssertNil(SecretScrubber.scrub(line: line), "false positive on: \(line)")
        }
    }

    func testBareHighEntropyStringWithoutLabelIsNotFlagged() {
        XCTAssertNil(SecretScrubber.scrub(line: "d41d8cd98f00b204e9800998ecf8427e K9fT2vQ7mXp4LzR1wB6nYc8Jd3HsA5Ug"))
    }

    // MARK: - Integration with the redaction pipeline (per-node keying)

    private func extracted(_ main: [String], chrome: [String] = []) -> ExtractedText {
        let frameID = FrameID(value: 91)
        func regions(_ texts: [String], y: CGFloat) -> [TextRegion] {
            texts.enumerated().map { index, text in
                TextRegion(frameID: frameID, text: text, bounds: CGRect(x: 10, y: y + CGFloat(index) * 20, width: 300, height: 16), confidence: 0.9)
            }
        }
        return ExtractedText(
            frameID: frameID,
            timestamp: Date(timeIntervalSince1970: 1_700_000_000),
            regions: regions(main, y: 100),
            chromeRegions: regions(chrome, y: 5)
        )
    }

    func testScrubbedNodeKeepsOriginalRecoverableAndIndexedTextIsRebuiltConsistently() throws {
        let secretLine = "export OPENAI_API_KEY=\(openAIKey)"
        let input = extracted(["Terminal", secretLine, "done"], chrome: ["Fri 14:02"])

        let result = FrameProcessingQueue.applySecretScrubbingForTesting(
            to: input,
            secret: "test-secret",
            actualFrameID: 91
        )

        XCTAssertEqual(result.sanitizedText.regions.map(\.text), ["Terminal", "export OPENAI_API_KEY=[REDACTED:api_key]", "done"])
        // FrameProcessingQueue derives node offsets from regions; fullText must be their join.
        XCTAssertEqual(result.sanitizedText.fullText, result.sanitizedText.regions.map(\.text).joined(separator: " "))
        XCTAssertFalse(result.sanitizedText.fullText.contains(openAIKey))
        XCTAssertEqual(result.redactedCombinedNodeOrders, Set([1]))
        XCTAssertTrue(result.originalsRecoverable)
        XCTAssertEqual(result.labelCounts, ["api_key": 1])

        let encrypted = try XCTUnwrap(result.encryptedRedactedTexts[1])
        let decrypted = ReversibleOCRScrambler.decryptOCRText(encrypted, frameID: 91, nodeOrder: 1, secret: "test-secret")
        XCTAssertEqual(decrypted, secretLine, "whole original node text is recoverable via the existing AES-GCM path")
        XCTAssertNil(result.encryptedRedactedTexts[0])
    }

    func testScrubbingWithoutMasterKeyStillKeepsSecretOutOfTheIndex() {
        let input = extracted(["DATABASE_URL=postgres://app:Tr0ub4dor&3xK@db.internal:5432/orders"])

        let result = FrameProcessingQueue.applySecretScrubbingForTesting(to: input, secret: nil)

        XCTAssertEqual(result.sanitizedText.fullText, "DATABASE_URL=[REDACTED:conn_string]")
        XCTAssertTrue(result.redactedCombinedNodeOrders.isEmpty, "no key: nothing may be queued for pixel rewrite")
        XCTAssertTrue(result.encryptedRedactedTexts.isEmpty)
        XCTAssertFalse(result.originalsRecoverable)
    }

    func testChromeRegionsUseCombinedNodeOrderNumbering() throws {
        let input = extracted(["hello", "world"], chrome: ["token=\(githubToken)"])
        let result = FrameProcessingQueue.applySecretScrubbingForTesting(to: input, secret: "k", actualFrameID: 91)
        // combined order = main.count + chromeIndex
        XCTAssertEqual(result.redactedCombinedNodeOrders, Set([2]))
        XCTAssertEqual(result.sanitizedText.chromeRegions[0].text, "token=[REDACTED:github_token]")
        XCTAssertNotNil(result.encryptedRedactedTexts[2])
    }

    func testCleanFrameIsReturnedUntouched() {
        let input = extracted(["Quarterly planning", "Revenue up 12% on 2024-09-30"])
        let result = FrameProcessingQueue.applySecretScrubbingForTesting(to: input, secret: "k")
        XCTAssertEqual(result.sanitizedText.regions.map(\.text), input.regions.map(\.text))
        XCTAssertTrue(result.redactedCombinedNodeOrders.isEmpty)
        XCTAssertTrue(result.labelCounts.isEmpty)
    }

    func testScrubberIsOffUnlessExplicitlyEnabled() {
        let suite = "secret-scrubber-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        XCTAssertFalse(FrameProcessingQueue.isSecretScrubberEnabled(defaults: defaults))
        defaults.set(true, forKey: ReversibleOCRScrambler.secretScrubberEnabledDefaultsKey)
        XCTAssertTrue(FrameProcessingQueue.isSecretScrubberEnabled(defaults: defaults))
    }
}
