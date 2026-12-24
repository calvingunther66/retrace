import Foundation

/// Deterministic, pattern-based detector/replacer for secrets and payment data in OCR text.
///
/// This is a pure function over strings: no I/O, no model, no randomness. It is OPT-IN
/// (see `ReversibleOCRScrambler.secretScrubberEnabledDefaultsKey`, default off) and is wired
/// into `FrameProcessingQueue`, which decides how originals are kept recoverable.
///
/// Detected spans are replaced with `[REDACTED:<label>]` in the text that gets indexed.
/// Labels: `aws_key`, `github_token`, `stripe_key`, `slack_token`, `api_key`, `jwt`, `pem`,
/// `conn_string`, `card`, `secret` (value next to a key/secret/password label), `bearer`.
///
/// Scope and honesty about limits:
/// - It only sees what OCR produced. A token split across two OCR observations, or one
///   where OCR misread a character in a checksummed field (card digits), is not caught.
/// - Label matching treats `_` as a separator, so `AWS_SECRET_ACCESS_KEY=` and `DB_PASSWORD=`
///   count as labelled, while `tokens: 1,024` does not.
/// - Unlabelled random strings are never flagged. Bare UUIDs, git hashes, ISBNs, version
///   strings and timestamps are deliberately left alone; a "high-entropy" rule only fires
///   for the value right after a `key`/`secret`/`token`/`password` style label.
/// - PEM private keys are the one multi-observation pattern: OCR returns a key as one
///   region per line, so detection runs across the ordered region list.
enum SecretScrubber {
    struct Result: Equatable {
        /// Replacement text, keyed by index into the scanned `texts` array. Only changed
        /// entries are present. Length is NOT preserved (placeholders differ in length), so
        /// callers must rebuild `fullText`/offsets from the new texts.
        var replacements: [Int: String] = [:]
        /// Number of spans replaced, per label.
        var labelCounts: [String: Int] = [:]

        var isEmpty: Bool { replacements.isEmpty }
    }

    static func placeholder(for label: String) -> String { "[REDACTED:\(label)]" }

    /// Scrubs `texts`, which must be in on-screen reading order (the order OCR regions are
    /// indexed in) so multi-line blocks such as PEM keys can be followed across entries.
    static func scrub(_ texts: [String]) -> Result {
        var result = Result()
        var working = texts
        var blockConsumed: Set<Int> = []

        // 1. PEM private keys spanning several OCR regions.
        var index = 0
        while index < working.count {
            guard let begin = pemBeginRegex.firstMatch(
                in: working[index], range: nsRange(working[index])
            ), !pemSingleRegionRegex.matches(working[index]) else {
                index += 1
                continue
            }
            let beginText = working[index] as NSString
            var lastIndex = index
            var cursor = index + 1
            let maxBlockRegions = 200
            while cursor < working.count, cursor - index <= maxBlockRegions {
                let line = working[cursor]
                if pemEndRegex.matches(line) {
                    lastIndex = cursor
                    break
                }
                guard isBase64KeyLine(line) else { break }
                lastIndex = cursor
                cursor += 1
            }
            let prefix = beginText.substring(to: begin.range.location)
            working[index] = prefix + placeholder(for: "pem")
            result.replacements[index] = working[index]
            blockConsumed.insert(index)
            if lastIndex > index {
                for blockIndex in (index + 1)...lastIndex {
                    // Continuation lines of the same key: blank, keep length.
                    working[blockIndex] = String(repeating: " ", count: working[blockIndex].count)
                    result.replacements[blockIndex] = working[blockIndex]
                    blockConsumed.insert(blockIndex)
                }
            }
            result.labelCounts["pem", default: 0] += 1
            index = lastIndex + 1
        }

        // 2. Everything that fits inside one region.
        for (offset, text) in working.enumerated() where !blockConsumed.contains(offset) {
            guard let scrubbed = scrub(line: text) else { continue }
            working[offset] = scrubbed.text
            result.replacements[offset] = scrubbed.text
            for (label, count) in scrubbed.labelCounts {
                result.labelCounts[label, default: 0] += count
            }
        }
        return result
    }

    /// Single-region scrub. Returns nil when nothing matched.
    static func scrub(line text: String) -> (text: String, labelCounts: [String: Int])? {
        guard text.count >= 8 else { return nil }
        let ns = text as NSString
        var accepted: [(range: NSRange, label: String)] = []

        func overlapsAccepted(_ range: NSRange) -> Bool {
            accepted.contains { NSIntersectionRange($0.range, range).length > 0 }
        }

        // Detectors run in priority order; the first to claim a span wins.
        for detector in detectors {
            for match in detector.regex.matches(in: text, options: [], range: NSRange(location: 0, length: ns.length)) {
                let range = detector.group == 0 ? match.range : match.range(at: detector.group)
                guard range.location != NSNotFound, range.length > 0 else { continue }
                let value = ns.substring(with: range)
                if let validate = detector.validate, !validate(value) { continue }
                guard !overlapsAccepted(range) else { continue }
                accepted.append((range, detector.label))
            }
        }

        for match in cardCandidateRegex.matches(in: text, options: [], range: NSRange(location: 0, length: ns.length)) {
            let candidate = ns.substring(with: match.range)
            guard isPaymentCardNumber(candidate), !overlapsAccepted(match.range) else { continue }
            accepted.append((match.range, "card"))
        }

        guard !accepted.isEmpty else { return nil }

        let mutable = NSMutableString(string: text)
        var counts: [String: Int] = [:]
        for item in accepted.sorted(by: { $0.range.location > $1.range.location }) {
            mutable.replaceCharacters(in: item.range, with: placeholder(for: item.label))
            counts[item.label, default: 0] += 1
        }
        return (mutable as String, counts)
    }

    // MARK: - Detectors

    private struct Detector {
        let label: String
        let regex: NSRegularExpression
        /// Capture group to replace (0 = whole match).
        let group: Int
        let validate: ((String) -> Bool)?
    }

    private static func make(
        _ label: String,
        _ pattern: String,
        group: Int = 0,
        options: NSRegularExpression.Options = [],
        validate: ((String) -> Bool)? = nil
    ) -> Detector {
        // Patterns are compile-time constants; a failure here is a programming error.
        // swiftlint:disable:next force_try
        Detector(label: label, regex: try! NSRegularExpression(pattern: pattern, options: options), group: group, validate: validate)
    }

    private static let detectors: [Detector] = [
        make("pem", #"[-–—]{3,}\s*BEGIN (?:[A-Z0-9]+ )*PRIVATE KEY(?: BLOCK)?\s*[-–—]{3,}[\s\S]*?[-–—]{3,}\s*END (?:[A-Z0-9]+ )*PRIVATE KEY(?: BLOCK)?\s*[-–—]{3,}"#),
        make("jwt", #"\beyJ[A-Za-z0-9_-]{5,}\.eyJ[A-Za-z0-9_-]{5,}\.[A-Za-z0-9_-]{5,}"#),
        make("aws_key", #"\b(?:AKIA|ASIA|AGPA|AIDA|AROA|ANPA|ANVA|AIPA)[A-Z0-9]{16}\b"#),
        make("github_token", #"\b(?:gh[pousr]_[A-Za-z0-9]{36,255}|github_pat_[A-Za-z0-9_]{22,255})\b"#),
        make("stripe_key", #"\b(?:(?:sk|rk)_(?:live|test)_[A-Za-z0-9]{16,}|whsec_[A-Za-z0-9]{24,})\b"#),
        make("slack_token", #"\bxox[abposr]-[A-Za-z0-9-]{10,}|https://hooks\.slack\.com/services/T[A-Za-z0-9]+/B[A-Za-z0-9]+/[A-Za-z0-9]+"#),
        make("api_key", #"\bsk-ant-[A-Za-z0-9_-]{20,}"#),
        make("api_key", #"\bsk-(?:proj-|svcacct-|admin-)?[A-Za-z0-9_-]{32,}"#, validate: looksRandomToken),
        make("api_key", #"\bAIza[0-9A-Za-z_-]{35}\b"#),
        make("conn_string", #"\b[a-zA-Z][a-zA-Z0-9+.-]{1,24}://[^\s:/@"'<>]{0,64}:[^\s@/"'<>]{3,128}@[^\s"'<>]+"#),
        make("bearer", #"\bBearer\s+([A-Za-z0-9._~+/=-]{20,})"#, group: 1, options: [.caseInsensitive], validate: looksRandomToken),
        // Value right after a key/secret/token label: high-entropy and long enough.
        make(
            "secret",
            #"(?<![A-Za-z0-9])(?:api[_ -]?key|apikey|secret(?:[_ -]?key)?|client[_ -]?secret|access[_ -]?(?:key|token)|auth[_ -]?token|private[_ -]?key|token)(?![A-Za-z0-9])["']?\s*[:=]\s*["']?([^\s"'<>,;]{16,200})"#,
            group: 1,
            options: [.caseInsensitive],
            validate: looksLikeGeneratedSecret
        ),
        // Passwords are often human-chosen, so only a length floor and mask/placeholder exclusions apply.
        make(
            "secret",
            #"(?<![A-Za-z0-9])(?:passwd|password|pwd)(?![A-Za-z0-9])["']?\s*[:=]\s*["']?([^\s"'<>,;]{8,200})"#,
            group: 1,
            options: [.caseInsensitive],
            validate: looksLikeLiteralPassword
        ),
    ]

    private static let pemBeginRegex = try! NSRegularExpression(
        pattern: #"[-–—]{3,}\s*BEGIN (?:[A-Z0-9]+ )*PRIVATE KEY(?: BLOCK)?\s*[-–—]{3,}"#
    )
    private static let pemEndRegex = try! NSRegularExpression(
        pattern: #"[-–—]{3,}\s*END (?:[A-Z0-9]+ )*PRIVATE KEY(?: BLOCK)?\s*[-–—]{3,}"#
    )
    /// A region that carries a whole key by itself is handled by the `pem` detector.
    private static let pemSingleRegionRegex = try! NSRegularExpression(
        pattern: #"[-–—]{3,}\s*BEGIN (?:[A-Z0-9]+ )*PRIVATE KEY(?: BLOCK)?\s*[-–—]{3,}[\s\S]*?[-–—]{3,}\s*END (?:[A-Z0-9]+ )*PRIVATE KEY"#
    )
    private static let base64KeyLineRegex = try! NSRegularExpression(pattern: #"^\s*[A-Za-z0-9+/=]{16,}\s*$"#)
    private static let cardCandidateRegex = try! NSRegularExpression(
        pattern: #"(?<![\d.])\d(?:[ -]?\d){12,18}(?![\d])"#
    )

    private static func isBase64KeyLine(_ line: String) -> Bool {
        base64KeyLineRegex.matches(line)
    }

    // MARK: - Validators

    /// Has digits plus both letter cases: rejects kebab-case slugs and plain words that
    /// happen to follow `sk-` or `Bearer`.
    private static func looksRandomToken(_ value: String) -> Bool {
        let hasDigit = value.contains(where: \.isNumber)
        let hasUpper = value.contains(where: \.isUppercase)
        let hasLower = value.contains(where: \.isLowercase)
        return hasDigit && hasUpper && hasLower
    }

    /// Value after a key/secret/token label: >= 16 chars, >= 2 character classes and
    /// Shannon entropy >= 3.0 bits/char, and not a mask, variable reference or call.
    private static func looksLikeGeneratedSecret(_ value: String) -> Bool {
        guard !isMaskOrReference(value) else { return false }
        let classes = [
            value.contains(where: \.isLowercase),
            value.contains(where: \.isUppercase),
            value.contains(where: \.isNumber),
            value.contains(where: { !$0.isLetter && !$0.isNumber })
        ].filter { $0 }.count
        guard classes >= 2 else { return false }
        return shannonEntropy(value) >= 3.0
    }

    private static func looksLikeLiteralPassword(_ value: String) -> Bool {
        !isMaskOrReference(value)
    }

    private static func isMaskOrReference(_ value: String) -> Bool {
        if value.hasPrefix("[REDACTED") { return true }
        // "••••••", "******", "xxxxxxxx", "........"
        if Set(value).count == 1 { return true }
        if value.allSatisfy({ "•*●·.xX_-".contains($0) }) { return true }
        // $ENV_VAR, ${ENV}, <placeholder>, {{template}}, getenv(...), process.env.X
        if let first = value.first, "$<{%@".contains(first) { return true }
        if value.contains("(") || value.contains(")") { return true }
        let lowered = value.lowercased()
        if lowered.hasPrefix("process.env") || lowered.hasPrefix("os.environ") || lowered.hasPrefix("env.") {
            return true
        }
        return false
    }

    static func shannonEntropy(_ value: String) -> Double {
        guard !value.isEmpty else { return 0 }
        var frequencies: [Character: Int] = [:]
        for character in value { frequencies[character, default: 0] += 1 }
        let length = Double(value.count)
        return frequencies.values.reduce(0.0) { partial, count in
            let probability = Double(count) / length
            return partial - probability * log2(probability)
        }
    }

    // MARK: - Payment cards

    /// True when `candidate` (digits possibly separated by single spaces or hyphens) is
    /// shaped like a card number AND has a known issuer prefix/length AND passes Luhn.
    /// The prefix/length table is what keeps ISBN-13 (978/979), EAN/UPC barcodes, epoch
    /// timestamps and long numeric IDs out; Luhn alone would pass ~10% of them.
    static func isPaymentCardNumber(_ candidate: String) -> Bool {
        let groups = candidate.split(whereSeparator: { $0 == " " || $0 == "-" }).map(String.init)
        guard !groups.isEmpty, groups.allSatisfy({ $0.allSatisfy(\.isASCII) && $0.allSatisfy(\.isNumber) }) else {
            return false
        }
        // Mixed separators ("4111 1111-1111 1111") are not how cards are printed.
        let separators = Set(candidate.filter { $0 == " " || $0 == "-" })
        guard separators.count <= 1 else { return false }
        let digits = groups.joined()
        guard (13...19).contains(digits.count) else { return false }

        if groups.count > 1 {
            let sizes = groups.map(\.count)
            let evenGroups = sizes.dropLast().allSatisfy { $0 == 4 } && (1...7).contains(sizes.last ?? 0)
            let amex = sizes == [4, 6, 5]
            let diners = sizes == [4, 6, 4]
            guard evenGroups || amex || diners else { return false }
        }
        guard hasKnownIssuerShape(digits) else { return false }
        return passesLuhn(digits)
    }

    private static func hasKnownIssuerShape(_ digits: String) -> Bool {
        let count = digits.count
        func prefix(_ length: Int) -> Int { Int(digits.prefix(length)) ?? -1 }
        // American Express
        if count == 15, [34, 37].contains(prefix(2)) { return true }
        // Visa (16/19 only: 13-digit Visa is long retired and collides with EAN-13 barcodes)
        if (count == 16 || count == 19), digits.first == "4" { return true }
        // Mastercard
        if count == 16, (51...55).contains(prefix(2)) || (2221...2720).contains(prefix(4)) { return true }
        // Discover, UnionPay, JCB (16-19)
        if (16...19).contains(count) {
            if prefix(4) == 6011 || prefix(2) == 65 || (644...649).contains(prefix(3)) { return true }
            if prefix(2) == 62 { return true }
            if (3528...3589).contains(prefix(4)) { return true }
        }
        // Diners Club
        if (14...19).contains(count), [36, 38, 39].contains(prefix(2)) || (300...305).contains(prefix(3)) {
            return true
        }
        return false
    }

    static func passesLuhn(_ digits: String) -> Bool {
        var sum = 0
        var double = false
        for character in digits.reversed() {
            guard let value = character.wholeNumberValue else { return false }
            var addend = value
            if double {
                addend *= 2
                if addend > 9 { addend -= 9 }
            }
            sum += addend
            double.toggle()
        }
        return sum % 10 == 0
    }

    // MARK: - Helpers

    private static func nsRange(_ text: String) -> NSRange {
        NSRange(location: 0, length: (text as NSString).length)
    }
}

private extension NSRegularExpression {
    func matches(_ text: String) -> Bool {
        firstMatch(in: text, range: NSRange(location: 0, length: (text as NSString).length)) != nil
    }

    func firstMatch(in text: String, range: NSRange) -> NSTextCheckingResult? {
        firstMatch(in: text, options: [], range: range)
    }
}
