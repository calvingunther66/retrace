import SwiftUI
import Shared
import AppKit
import App
import Database
import Carbon.HIToolbox
import ScreenCaptureKit
import SQLCipher
import ServiceManagement
import Darwin
import Carbon
import UniformTypeIdentifiers

extension SettingsView {
    var phraseLevelRedactionPhrases: [String] {
        if let data = phraseLevelRedactionPhrasesRaw.data(using: .utf8),
           let decoded = try? JSONDecoder().decode([String].self, from: data) {
            return normalizePhraseLevelRedactionPhrases(decoded)
        }

        let fallback = phraseLevelRedactionPhrasesRaw
            .split(whereSeparator: { $0 == "," || $0 == "\n" })
            .map(String.init)
        return normalizePhraseLevelRedactionPhrases(fallback)
    }

    @ViewBuilder
    func redactionSettingsSubcard<Content: View>(
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            content()
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: .radiusMd, style: .continuous)
                .fill(Color.retraceSurfaceSunken)
        )
        .overlay(
            RoundedRectangle(cornerRadius: .radiusMd, style: .continuous)
                .stroke(Color.retraceBorder, lineWidth: 1)
        )
    }

    @ViewBuilder
    var phraseLevelRedactionCard: some View {
        ModernSettingsCard(title: "Phrase Level Redaction", icon: "text.viewfinder") {
            VStack(alignment: .leading, spacing: 14) {
                Text("Hide matching text from search and the timeline. The text itself is encrypted with your master key; the matching area of the recording is only obfuscated by a reversible scramble (not encryption), so it deters casual viewing but is not a security boundary.")
                    .font(.retraceMeta)
                    .foregroundColor(.retraceMuted)

                redactionSettingsSubcard {
                    ModernToggleRow(
                        title: "Redact on Keyword",
                        subtitle: hasMasterKeyInKeychain
                            ? "Hide matching text and obfuscate its pixels; the original text is encrypted with the master key stored in Keychain"
                            : "Requires creating a master key in Keychain before this feature can turn on",
                        isOn: phraseLevelRedactionBinding
                    )

                    if phraseLevelRedactionEnabled {
                        Divider().overlay(Color.retraceBorder)

                        VStack(alignment: .leading, spacing: 8) {
                            Text("Keywords and phrases")
                                .font(.retraceCaptionBold)
                                .foregroundColor(.retraceSecondary)

                            HStack(spacing: 10) {
                                TextField("Type a phrase and press Return", text: $phraseLevelRedactionInput)
                                    .textFieldStyle(.plain)
                                    .font(.retraceCallout)
                                    .foregroundColor(.retraceInk)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 9)
                                    .background(
                                        RoundedRectangle(cornerRadius: .radiusSm, style: .continuous)
                                            .fill(Color.retraceSurface)
                                    )
                                    .overlay(
                                        RoundedRectangle(cornerRadius: .radiusSm, style: .continuous)
                                            .stroke(Color.retraceBorderStrong, lineWidth: 1)
                                    )
                                    .onSubmit {
                                        addPhraseLevelRedactionPhrase()
                                    }

                                Button("Add") {
                                    addPhraseLevelRedactionPhrase()
                                }
                                .buttonStyle(RetraceButtonStyle(.primary, size: .sm))
                                .disabled(phraseLevelRedactionInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                            }
                        }

                        if phraseLevelRedactionPhrases.isEmpty {
                            Text("No keywords configured yet.")
                                .font(.retraceMeta)
                                .foregroundColor(.retraceInk2)
                        } else {
                            LazyVGrid(
                                columns: [GridItem(.adaptive(minimum: 170), spacing: 8)],
                                alignment: .leading,
                                spacing: 8
                            ) {
                                ForEach(phraseLevelRedactionPhrases, id: \.self) { phrase in
                                    HStack(spacing: 8) {
                                        Text(phrase)
                                            .font(.retraceCaption)
                                            .foregroundColor(.retracePrimary)
                                            .lineLimit(1)
                                            .truncationMode(.tail)

                                        Spacer(minLength: 0)

                                        Button {
                                            removePhraseLevelRedactionPhrase(phrase)
                                        } label: {
                                            RetraceSymbol("xmark", size: 10, weight: .bold)
                                                .foregroundColor(.retraceInk2)
                                        }
                                        .buttonStyle(.plain)
                                    }
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 7)
                                    .background(
                                        Capsule(style: .continuous)
                                            .fill(Color.retraceSurface)
                                    )
                                    .overlay(
                                        Capsule(style: .continuous)
                                            .stroke(Color.retraceBorder, lineWidth: 1)
                                    )
                                }
                            }
                        }
                    }
                }

                redactionSettingsSubcard {
                    SecretScrubberToggleRow(hasMasterKey: hasMasterKeyInKeychain) { enabled in
                        recordSecretScrubberToggleMetric(enabled: enabled)
                    }
                }
            }
        }
    }

    func recordSecretScrubberToggleMetric(enabled: Bool) {
        Task {
            let payload: [String: Any] = [
                "enabled": enabled,
                "hasMasterKey": hasMasterKeyInKeychain,
                "source": "settings"
            ]
            let metadata = Self.inPageURLMetricMetadata(payload)
            try? await coordinatorWrapper.coordinator.recordMetricEvent(
                metricType: .secretScrubberToggle,
                metadata: metadata
            )
        }
    }

    func normalizePhraseLevelRedactionPhrases(_ phrases: [String]) -> [String] {
        var seen: Set<String> = []
        var normalized: [String] = []
        normalized.reserveCapacity(phrases.count)

        for phrase in phrases {
            let trimmed = phrase.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let dedupeKey = trimmed.lowercased()
            guard seen.insert(dedupeKey).inserted else { continue }
            normalized.append(trimmed)
        }

        return normalized
    }

    func persistPhraseLevelRedactionPhrases(_ phrases: [String], action: String) {
        let normalized = normalizePhraseLevelRedactionPhrases(phrases)
        if let data = try? JSONEncoder().encode(normalized),
           let encoded = String(data: data, encoding: .utf8) {
            phraseLevelRedactionPhrasesRaw = encoded
            Task { @MainActor in
                showSettingsToast("Keyword redaction rules updated")
            }
            recordPhraseLevelRedactionRulesMetric(action: action, phraseCount: normalized.count)
            return
        }
        phraseLevelRedactionPhrasesRaw = "[]"
    }

    func addPhraseLevelRedactionPhrase() {
        guard phraseLevelRedactionEnabled else { return }
        let input = phraseLevelRedactionInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !input.isEmpty else { return }
        var phrases = phraseLevelRedactionPhrases
        phrases.append(input)
        persistPhraseLevelRedactionPhrases(phrases, action: "add")
        phraseLevelRedactionInput = ""
    }

    func removePhraseLevelRedactionPhrase(_ phrase: String) {
        guard phraseLevelRedactionEnabled else { return }
        var phrases = phraseLevelRedactionPhrases
        phrases.removeAll { $0.caseInsensitiveCompare(phrase) == .orderedSame }
        persistPhraseLevelRedactionPhrases(phrases, action: "remove")
    }

    func recordPhraseLevelRedactionRulesMetric(action: String, phraseCount: Int) {
        Task {
            let payload: [String: Any] = [
                "action": action,
                "phraseCount": phraseCount
            ]
            let metadata = Self.inPageURLMetricMetadata(payload)
            try? await coordinatorWrapper.coordinator.recordMetricEvent(
                metricType: .phraseLevelRedactionRulesUpdated,
                metadata: metadata
            )
        }
    }

    @ViewBuilder
    func redactionRuleEditor(text: Binding<String>, placeholder: String) -> some View {
        ZStack(alignment: .topLeading) {
            if text.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text(placeholder)
                    .font(.retraceCaption)
                    .foregroundColor(.retraceMuted)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .allowsHitTesting(false)
            }

            TextEditor(text: text)
                .font(.retraceCaption)
                .foregroundColor(.retraceInk)
                .scrollContentBackground(.hidden)
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
        }
        .frame(minHeight: 90)
        .background(
            RoundedRectangle(cornerRadius: .radiusSm, style: .continuous)
                .fill(Color.retraceSurface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: .radiusSm, style: .continuous)
                .stroke(Color.retraceBorderStrong, lineWidth: 1)
        )
    }
}

/// Opt-in toggle for the pattern-based secret/card scrubber. Standalone view (own
/// `@AppStorage`) because extensions on `SettingsView` cannot add stored properties.
/// Off by default; the key is read by `FrameProcessingQueue` for each new capture.
struct SecretScrubberToggleRow: View {
    @AppStorage(
        ReversibleOCRScrambler.secretScrubberEnabledDefaultsKey,
        store: UserDefaults(suiteName: ReversibleOCRScrambler.settingsSuiteName)
    ) private var isEnabled = false

    let hasMasterKey: Bool
    let onChange: (Bool) -> Void

    var body: some View {
        ModernToggleRow(
            title: "Scrub secrets and card numbers",
            subtitle: subtitle,
            isOn: Binding(
                get: { isEnabled },
                set: { newValue in
                    guard newValue != isEnabled else { return }
                    isEnabled = newValue
                    onChange(newValue)
                }
            )
        )
    }

    private var subtitle: String {
        let behavior = "Replaces API keys, tokens, private keys, credentialed URLs and card numbers in searchable text with [REDACTED:type] placeholders. Pattern-based: it can miss secrets and occasionally flag harmless text. Applies to new captures only."
        if hasMasterKey {
            return behavior + " Matching lines are also scrambled in the recording, and you can reveal them with your master key."
        }
        return behavior + " Without a master key the originals are not kept, so they cannot be revealed later."
    }
}
