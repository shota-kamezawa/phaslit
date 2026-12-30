import Foundation

/// Supported UI languages for Phaslit.
///
/// English is the base development region and fallback language. Adding a new language
/// only requires adding a case here plus `<lang>.lproj/{Localizable,InfoPlist}.strings`.
package enum PhaslitLanguage: String, CaseIterable, Sendable, Equatable, Hashable {
    case en
    case ja

    /// Default language used when none of the OS preferred languages is supported.
    package static let fallback: Self = .en

    /// Foundation locale matching this language identifier.
    package var locale: Locale {
        Locale(identifier: rawValue)
    }

    /// Resolves the first supported language from an ordered list of preferred language identifiers.
    ///
    /// Unrecognized or empty identifiers fall back to `.en`.
    package static func resolve(preferredLanguages: [String]) -> Self {
        for rawIdentifier in preferredLanguages {
            let trimmed = rawIdentifier.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !trimmed.isEmpty else { continue }
            let primarySubtag =
                trimmed.split(whereSeparator: { $0 == "-" || $0 == "_" || $0 == "@" }).first.map(String.init) ?? ""
            if let matched = Self(rawValue: primarySubtag) {
                return matched
            }
        }
        return .fallback
    }
}

/// Thin localization lookup API backed by `Localizable.strings` inside `PhaslitLocalization`.
package enum PhaslitL10n {
    /// Expected SwiftPM resource bundle name embedded under `Contents/Resources/` in `Phaslit.app`.
    package static let resourceBundleName = "Phaslit_PhaslitLocalization.bundle"

    @TaskLocal
    private static var languageOverride: PhaslitLanguage?

    private static let missingKeySentinel = "\u{001F}__PHASLIT_MISSING_KEY__\u{001F}"

    private static let resourceBundle: Bundle = resolveResourceBundle()

    private static let languageBundles: [PhaslitLanguage: Bundle] = {
        var cache: [PhaslitLanguage: Bundle] = [:]
        for language in PhaslitLanguage.allCases {
            if let bundle = languageBundle(for: language, in: resourceBundle) {
                cache[language] = bundle
            }
        }
        return cache
    }()

    /// Effective language for the current execution context.
    package static var currentLanguage: PhaslitLanguage {
        languageOverride ?? PhaslitLanguage.resolve(preferredLanguages: Locale.preferredLanguages)
    }

    /// Effective locale corresponding to `currentLanguage`.
    package static var currentLocale: Locale {
        currentLanguage.locale
    }

    /// Executes `body` with a deterministic language override scoped to the current task or thread.
    package static func withLanguage<T>(
        _ language: PhaslitLanguage,
        perform body: () throws -> T
    ) rethrows -> T {
        try $languageOverride.withValue(language, operation: body)
    }

    #if compiler(>=6.2)
        /// Executes an asynchronous `body` with a deterministic language override scoped to the current task.
        package nonisolated(nonsending) static func withLanguage<T>(
            _ language: PhaslitLanguage,
            perform body: nonisolated(nonsending) () async throws -> T
        ) async rethrows -> T {
            try await $languageOverride.withValue(language, operation: body)
        }
    #else
        /// Executes an asynchronous `body` with a deterministic language override scoped to the current task.
        package static func withLanguage<T>(
            _ language: PhaslitLanguage,
            isolation: isolated (any Actor)? = #isolation,
            perform body: () async throws -> T
        ) async rethrows -> T {
            try await $languageOverride.withValue(language, operation: body, isolation: isolation)
        }
    #endif

    /// Looks up a localized string for `key` in the active (or explicitly specified) language.
    package static func string(
        _ key: String,
        table: String? = nil,
        language: PhaslitLanguage? = nil
    ) -> String {
        let effectiveLanguage = language ?? currentLanguage
        return lookupCachedString(key, table: table, language: effectiveLanguage)
    }

    /// Formats a localized template string using the effective language's locale.
    package static func format(
        _ key: String,
        table: String? = nil,
        language: PhaslitLanguage? = nil,
        _ arguments: any CVarArg...
    ) -> String {
        format(key, table: table, language: language, arguments: arguments)
    }

    /// Formats a localized template string with an argument array using the effective language's locale.
    package static func format(
        _ key: String,
        table: String? = nil,
        language: PhaslitLanguage? = nil,
        arguments: [any CVarArg]
    ) -> String {
        let effectiveLanguage = language ?? currentLanguage
        let template = lookupCachedString(key, table: table, language: effectiveLanguage)
        return String(format: template, locale: effectiveLanguage.locale, arguments: arguments)
    }

    /// Resolves the localization resource bundle, preferring an app bundle's `Contents/Resources/` copy.
    static func resolveResourceBundle(
        mainBundle: Bundle = .main,
        moduleBundle: @autoclosure () -> Bundle = .module
    ) -> Bundle {
        if let resourceURL = mainBundle.resourceURL {
            let embeddedBundleURL = resourceURL.appendingPathComponent(resourceBundleName)
            if let embeddedBundle = Bundle(url: embeddedBundleURL) {
                return embeddedBundle
            }
        }
        return moduleBundle()
    }

    private static func lookupCachedString(
        _ key: String,
        table: String?,
        language: PhaslitLanguage
    ) -> String {
        lookupString(
            key,
            table: table,
            language: language,
            in: resourceBundle,
            bundleForLanguage: { languageBundles[$0] }
        )
    }

    static func languageBundle(for language: PhaslitLanguage, in baseBundle: Bundle) -> Bundle? {
        guard let lprojPath = baseBundle.path(forResource: language.rawValue, ofType: "lproj") else {
            return nil
        }
        return Bundle(path: lprojPath)
    }

    static func lookupString(
        _ key: String,
        table: String?,
        language: PhaslitLanguage,
        in baseBundle: Bundle,
        bundleForLanguage: ((PhaslitLanguage) -> Bundle?)? = nil
    ) -> String {
        let resolve = bundleForLanguage ?? { languageBundle(for: $0, in: baseBundle) }
        if let localized = localizedValue(forKey: key, table: table, in: resolve(language)) {
            return localized
        }
        if language != .fallback,
            let fallbackValue = localizedValue(forKey: key, table: table, in: resolve(.fallback))
        {
            return fallbackValue
        }
        if let baseValue = localizedValue(forKey: key, table: table, in: baseBundle) {
            return baseValue
        }
        return key
    }

    private static func localizedValue(forKey key: String, table: String?, in bundle: Bundle?) -> String? {
        guard let bundle else { return nil }
        let value = bundle.localizedString(forKey: key, value: missingKeySentinel, table: table)
        return value == missingKeySentinel ? nil : value
    }
}
