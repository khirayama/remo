import Foundation
import Observation
import SwiftUI

enum AppTheme: String, CaseIterable, Decodable {
    case system, light, dark

    var label: String {
        switch self {
        case .system: tr("システム")
        case .light: tr("ライト")
        case .dark: tr("ダーク")
        }
    }

    /// Nil follows the device.
    var colorScheme: ColorScheme? {
        switch self {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
    }
}

enum AppLanguage: String, CaseIterable, Decodable {
    case ja, en

    /// A language's own name, the same in every language.
    var label: String { self == .ja ? "日本語" : "English" }

    static var device: AppLanguage {
        Locale.preferredLanguages.first?.hasPrefix("ja") == true ? .ja : .en
    }
}

/// Nil until chosen on this device or on another one of the account.
struct DisplaySettings: Decodable, Equatable {
    var theme: AppTheme?
    var language: AppLanguage?

    var isEmpty: Bool { theme == nil && language == nil }
}

/// The theme and the language. They work without an account; while signed in
/// they follow it to its other devices (`AuthStore`).
@Observable
final class Preferences {
    static let shared = Preferences()

    private(set) var chosen: DisplaySettings
    /// Moves with every choice and every save, so an older answer from the API is not applied over it.
    @ObservationIgnored private(set) var revision = 0

    var theme: AppTheme { chosen.theme ?? .system }
    var language: AppLanguage { chosen.language ?? .device }

    @ObservationIgnored private let defaults: UserDefaults
    private static let themeKey = "remo.theme"
    private static let languageKey = "remo.language"
    /// These hold the id of the account a choice still has to be saved to.
    private static let unsavedThemeKey = "remo.theme.unsaved"
    private static let unsavedLanguageKey = "remo.language.unsaved"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        chosen = DisplaySettings(
            theme: defaults.string(forKey: Self.themeKey).flatMap(AppTheme.init),
            language: defaults.string(forKey: Self.languageKey).flatMap(AppLanguage.init)
        )
    }

    private func apply(_ settings: DisplaySettings) {
        if settings != chosen { chosen = settings }
        defaults.set(settings.theme?.rawValue, forKey: Self.themeKey)
        defaults.set(settings.language?.rawValue, forKey: Self.languageKey)
    }

    func choose(_ choice: DisplaySettings, accountID: String?) {
        revision += 1
        if choice.theme != nil { defaults.set(accountID, forKey: Self.unsavedThemeKey) }
        if choice.language != nil { defaults.set(accountID, forKey: Self.unsavedLanguageKey) }
        apply(DisplaySettings(theme: choice.theme ?? chosen.theme, language: choice.language ?? chosen.language))
    }

    /// Takes over what the account holds and returns what it lacks: a choice
    /// made here before signing in, or one that could not be saved.
    func settle(with account: DisplaySettings, accountID: String) -> DisplaySettings {
        var next = account
        var missing = DisplaySettings()
        if let theme = chosen.theme, account.theme == nil || defaults.string(forKey: Self.unsavedThemeKey) == accountID {
            next.theme = theme
            missing.theme = theme
        }
        if let language = chosen.language, account.language == nil || defaults.string(forKey: Self.unsavedLanguageKey) == accountID {
            next.language = language
            missing.language = language
        }
        apply(next)
        return missing
    }

    func markSaved(_ settings: DisplaySettings) {
        revision += 1
        if settings.theme != nil { defaults.removeObject(forKey: Self.unsavedThemeKey) }
        if settings.language != nil { defaults.removeObject(forKey: Self.unsavedLanguageKey) }
    }
}

private let english: [String: String] = {
    guard let url = Bundle.main.url(forResource: "en", withExtension: "json"),
          let data = try? Data(contentsOf: url)
    else { return [:] }
    return (try? JSONDecoder().decode([String: String].self, from: data)) ?? [:]
}()

/// The Japanese text is the key; `shared/locales/en.json` holds the English
/// for every platform. `{0}`, `{1}`… stand for the arguments. A view that
/// calls this is drawn again when the language changes.
func tr(_ text: String, _ arguments: CustomStringConvertible...) -> String {
    var translated = Preferences.shared.language == .en ? english[text] ?? text : text
    for (index, argument) in arguments.enumerated() {
        translated = translated.replacingOccurrences(of: "{\(index)}", with: argument.description)
    }
    return translated
}
