import Foundation
import PhaslitConcurrencyTestSupport
import Testing

@testable import PhaslitLocalization

struct LanguageResolutionCase: Sendable, CustomTestStringConvertible {
    let label: String
    let preferredLanguages: [String]
    let expected: PhaslitLanguage

    var testDescription: String { label }
}

struct LocalizedLookupCase: Sendable, CustomTestStringConvertible {
    let label: String
    let key: String
    let language: PhaslitLanguage
    let expected: String

    var testDescription: String { label }
}

@Suite("PhaslitLocalization Tests")
struct PhaslitLocalizationTests {
    @Test(
        "Resolves OS preferred languages with English fallback",
        arguments: [
            LanguageResolutionCase(
                label: "Japanese primary with region", preferredLanguages: ["ja-JP", "en-US"], expected: .ja),
            LanguageResolutionCase(
                label: "Japanese with underscore separator", preferredLanguages: ["ja_JP"], expected: .ja),
            LanguageResolutionCase(
                label: "Japanese with ICU modifier separator", preferredLanguages: ["ja@calendar=japanese"],
                expected: .ja),
            LanguageResolutionCase(label: "Uppercase Japanese tag", preferredLanguages: ["JA-JP"], expected: .ja),
            LanguageResolutionCase(
                label: "English primary ahead of Japanese", preferredLanguages: ["en-US", "ja-JP"], expected: .en),
            LanguageResolutionCase(
                label: "Unsupported primary falls through to Japanese", preferredLanguages: ["fr-FR", "ja-JP"],
                expected: .ja),
            LanguageResolutionCase(
                label: "Only unsupported languages fall back to English", preferredLanguages: ["fr-FR", "de-DE"],
                expected: .en),
            LanguageResolutionCase(
                label: "Empty preference list falls back to English", preferredLanguages: [], expected: .en),
            LanguageResolutionCase(
                label: "Whitespace-only entries are ignored", preferredLanguages: ["   ", "ja"], expected: .ja),
        ]
    )
    func resolvesPreferredLanguages(testCase: LanguageResolutionCase) {
        // When
        let resolved = PhaslitLanguage.resolve(preferredLanguages: testCase.preferredLanguages)

        // Then
        #expect(resolved == testCase.expected)
    }

    @Test(
        "Looks up localized strings from Bundle.module for en and ja",
        arguments: [
            LocalizedLookupCase(label: "app.name en", key: "app.name", language: .en, expected: "Phaslit"),
            LocalizedLookupCase(label: "app.name ja", key: "app.name", language: .ja, expected: "Phaslit"),
            LocalizedLookupCase(label: "common.cancel en", key: "common.cancel", language: .en, expected: "Cancel"),
            LocalizedLookupCase(label: "common.cancel ja", key: "common.cancel", language: .ja, expected: "キャンセル"),
            LocalizedLookupCase(label: "common.ok en", key: "common.ok", language: .en, expected: "OK"),
            LocalizedLookupCase(label: "common.ok ja", key: "common.ok", language: .ja, expected: "OK"),
        ]
    )
    func looksUpLocalizedStrings(testCase: LocalizedLookupCase) {
        // When
        let actual = PhaslitL10n.string(testCase.key, language: testCase.language)

        // Then
        #expect(actual == testCase.expected)
    }

    @Test("Formats positional arguments deterministically per language")
    func formatsPositionalArguments() {
        // When
        let enSemitones = PhaslitL10n.format("common.format.semitones", language: .en, 3)
        let jaSemitones = PhaslitL10n.format("common.format.semitones", language: .ja, 3)
        let enSummary = PhaslitL10n.format("common.format.summary", language: .en, "Space", "Active")
        let jaSummary = PhaslitL10n.format("common.format.summary", language: .ja, "Space", "有効")

        // Then
        #expect(enSemitones == "3 semitones")
        #expect(jaSemitones == "3 半音")
        #expect(enSummary == "Space (Active)")
        #expect(jaSummary == "Space (有効)")
    }

    @Test("withLanguage overrides and restores language deterministically across nested and async scopes")
    func withLanguageScopesAndRestores() async {
        // Given
        let baseline = PhaslitL10n.currentLanguage

        // When (nested synchronous scopes)
        let nestedResults = PhaslitL10n.withLanguage(.ja) {
            let outerLang = PhaslitL10n.currentLanguage
            let outerLocale = PhaslitL10n.currentLocale
            let outerCancel = PhaslitL10n.string("common.cancel")
            let innerResult = PhaslitL10n.withLanguage(.en) {
                (PhaslitL10n.currentLanguage, PhaslitL10n.string("common.cancel"))
            }
            let restoredOuterCancel = PhaslitL10n.string("common.cancel")
            return (outerLang, outerLocale.identifier, outerCancel, innerResult.0, innerResult.1, restoredOuterCancel)
        }

        // Then
        #expect(nestedResults.0 == .ja)
        #expect(nestedResults.1 == "ja")
        #expect(nestedResults.2 == "キャンセル")
        #expect(nestedResults.3 == .en)
        #expect(nestedResults.4 == "Cancel")
        #expect(nestedResults.5 == "キャンセル")
        #expect(PhaslitL10n.currentLanguage == baseline)

        // When (async scope)
        let asyncResult = await PhaslitL10n.withLanguage(.ja) {
            await Task.yield()
            return PhaslitL10n.string("common.cancel")
        }

        // Then
        #expect(asyncResult == "キャンセル")
        #expect(PhaslitL10n.currentLanguage == baseline)
    }

    @Test("withLanguage async overload preserves MainActor isolation")
    @MainActor
    func withLanguagePreservesMainActorIsolation() async {
        // Given
        let baseline = PhaslitL10n.currentLanguage

        // When
        let result = await PhaslitL10n.withLanguage(.ja) {
            MainActor.assertIsolated()
            await Task.yield()
            MainActor.assertIsolated()
            return PhaslitL10n.string("common.cancel")
        }

        // Then
        #expect(result == "キャンセル")
        #expect(PhaslitL10n.currentLanguage == baseline)
    }

    @Test("withLanguage isolates concurrent threads without cross-talk")
    func withLanguageIsolatesConcurrentThreads() {
        // Given
        let group = ManagedTestThreadGroup()
        let startGate = DispatchSemaphore(value: 0)
        final class ResultBox: @unchecked Sendable {
            private let lock = NSLock()
            private var values: [String] = []

            func append(_ value: String) {
                lock.lock()
                values.append(value)
                lock.unlock()
            }

            var snapshot: [String] {
                lock.lock()
                defer { lock.unlock() }
                return values
            }
        }
        let enResults = ResultBox()
        let jaResults = ResultBox()

        // When
        group.spawn(name: "test.l10n.en") {
            startGate.wait()
            PhaslitL10n.withLanguage(.en) {
                for _ in 0..<20 {
                    enResults.append(PhaslitL10n.string("common.cancel"))
                }
            }
        }
        group.spawn(name: "test.l10n.ja") {
            startGate.wait()
            PhaslitL10n.withLanguage(.ja) {
                for _ in 0..<20 {
                    jaResults.append(PhaslitL10n.string("common.cancel"))
                }
            }
        }
        startGate.signal()
        startGate.signal()

        // Then
        #expect(group.waitAll(timeout: 5.0))
        #expect(enResults.snapshot == Array(repeating: "Cancel", count: 20))
        #expect(jaResults.snapshot == Array(repeating: "キャンセル", count: 20))
    }

    @Test("Falls back to English or key when a language bundle or key is missing")
    func fallsBackToEnglishAndKey() throws {
        // Given: a synthetic bundle with en.lproj containing a key missing from ja.lproj
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent(
            "phaslit-l10n-test-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let enDir = tmpDir.appendingPathComponent("en.lproj", isDirectory: true)
        let jaDir = tmpDir.appendingPathComponent("ja.lproj", isDirectory: true)
        try FileManager.default.createDirectory(at: enDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: jaDir, withIntermediateDirectories: true)
        try "\"only.en\" = \"English Fallback\";\n".write(
            to: enDir.appendingPathComponent("Localizable.strings"),
            atomically: true,
            encoding: .utf8
        )
        try "\"only.ja\" = \"日本語のみ\";\n".write(
            to: jaDir.appendingPathComponent("Localizable.strings"),
            atomically: true,
            encoding: .utf8
        )
        let syntheticBundle = try #require(Bundle(url: tmpDir))

        // When
        let fallbackToEnglish = PhaslitL10n.lookupString("only.en", table: nil, language: .ja, in: syntheticBundle)
        let missingKey = PhaslitL10n.lookupString("nonexistent.key", table: nil, language: .ja, in: syntheticBundle)
        let missingFromModule = PhaslitL10n.string("nonexistent.key", language: .ja)

        // Then
        #expect(fallbackToEnglish == "English Fallback")
        #expect(missingKey == "nonexistent.key")
        #expect(missingFromModule == "nonexistent.key")
    }

    @Test("resolveResourceBundle prefers embedded Contents/Resources bundle when present")
    func resolveResourceBundlePrefersEmbeddedBundle() throws {
        // Given: a synthetic .app-like bundle whose Contents/Resources contains Phaslit_PhaslitLocalization.bundle
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent(
            "phaslit-app-bundle-\(UUID().uuidString)",
            isDirectory: true
        )
        let fakeApp = tmpDir.appendingPathComponent("Fake.app", isDirectory: true)
        let resourcesDir = fakeApp.appendingPathComponent("Contents/Resources", isDirectory: true)
        let embeddedBundleDir = resourcesDir.appendingPathComponent(
            PhaslitL10n.resourceBundleName,
            isDirectory: true
        )
        let enDir = embeddedBundleDir.appendingPathComponent("en.lproj", isDirectory: true)
        try FileManager.default.createDirectory(at: enDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        try "\"embedded.probe\" = \"From Embedded Bundle\";\n".write(
            to: enDir.appendingPathComponent("Localizable.strings"),
            atomically: true,
            encoding: .utf8
        )
        let fakeMainBundle = try #require(Bundle(url: fakeApp))

        // When
        var evaluatedModuleFallback = false
        let resolved = PhaslitL10n.resolveResourceBundle(
            mainBundle: fakeMainBundle,
            moduleBundle: {
                evaluatedModuleFallback = true
                return .module
            }()
        )
        let probed = PhaslitL10n.lookupString("embedded.probe", table: nil, language: .en, in: resolved)

        // Then
        #expect(!evaluatedModuleFallback)
        #expect(resolved.bundleURL.standardizedFileURL == embeddedBundleDir.standardizedFileURL)
        #expect(probed == "From Embedded Bundle")
    }

    @Test("resolveResourceBundle falls back lazily to module bundle when embedded bundle is absent")
    func resolveResourceBundleFallsBackToModuleBundle() throws {
        // Given: a synthetic bundle without Contents/Resources/Phaslit_PhaslitLocalization.bundle
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent(
            "phaslit-empty-app-bundle-\(UUID().uuidString)",
            isDirectory: true
        )
        let fakeApp = tmpDir.appendingPathComponent("Empty.app", isDirectory: true)
        let resourcesDir = fakeApp.appendingPathComponent("Contents/Resources", isDirectory: true)
        try FileManager.default.createDirectory(at: resourcesDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let fakeMainBundle = try #require(Bundle(url: fakeApp))

        // When
        var evaluatedModuleFallback = false
        let resolved = PhaslitL10n.resolveResourceBundle(
            mainBundle: fakeMainBundle,
            moduleBundle: {
                evaluatedModuleFallback = true
                return .module
            }()
        )

        // Then
        #expect(evaluatedModuleFallback)
        #expect(resolved.bundleURL.standardizedFileURL == Bundle.module.bundleURL.standardizedFileURL)
    }
}
