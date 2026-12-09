// Port of app/aemu/AppPrefs.kt: app-wide preferences (language, theme, accent, defaults for new systems).
import SwiftUI

final class AppPrefs: ObservableObject {
    static let themeSystem = 0
    static let themeLight = 1
    static let themeDark = 2

    private let defaults = UserDefaults.standard

    @Published var language: String {
        didSet {
            defaults.set(language, forKey: "lang")
            Loc.setLanguage(language)
            defaults.set([language.isEmpty ? "en" : language], forKey: "AppleLanguages")
        }
    }
    @Published var theme: Int { didSet { defaults.set(theme, forKey: "theme") } }
    @Published var accentColor: UInt32? {
        didSet { defaults.set(accentColor.map { Int($0) } ?? 0, forKey: "accent_color") }
    }
    @Published var dynamicColor: Bool { didSet { defaults.set(dynamicColor, forKey: "dynamic") } }
    @Published var library3d: Bool { didSet { defaults.set(library3d, forKey: "library_3d") } }
    @Published var newHome: Bool { didSet { defaults.set(newHome, forKey: "new_home") } }
    @Published var cutoutBarrier: Bool { didSet { defaults.set(cutoutBarrier, forKey: "cutout_barrier") } }
    @Published var autoCheckUpdates: Bool { didSet { defaults.set(autoCheckUpdates, forKey: "auto_check_updates") } }
    @Published var navbarStyle: String { didSet { defaults.set(navbarStyle, forKey: "navbar_style") } }
    @Published var skinHelpSeen: Bool { didSet { defaults.set(skinHelpSeen, forKey: "skin_help_seen") } }
    @Published var lastUpdateCheck: Double { didSet { defaults.set(lastUpdateCheck, forKey: "last_update_check") } }

    /// Defaults handed to every newly imported firmware (AppPrefs.defaults/setDefaults).
    @Published var defaultsForNewSystems: VmSettings {
        didSet {
            if let data = try? JSONEncoder().encode(defaultsForNewSystems) {
                defaults.set(data, forKey: "vm_defaults")
            }
        }
    }

    init() {
        language = defaults.string(forKey: "lang") ?? ""
        theme = defaults.object(forKey: "theme") as? Int ?? AppPrefs.themeSystem
        let accent = defaults.integer(forKey: "accent_color")
        accentColor = accent == 0 ? nil : UInt32(truncatingIfNeeded: accent)
        dynamicColor = defaults.object(forKey: "dynamic") as? Bool ?? true
        library3d = defaults.object(forKey: "library_3d") as? Bool ?? false
        newHome = defaults.object(forKey: "new_home") as? Bool ?? true
        cutoutBarrier = defaults.object(forKey: "cutout_barrier") as? Bool ?? false
        autoCheckUpdates = defaults.object(forKey: "auto_check_updates") as? Bool ?? true
        navbarStyle = defaults.string(forKey: "navbar_style") ?? "sunset"
        skinHelpSeen = defaults.object(forKey: "skin_help_seen") as? Bool ?? false
        lastUpdateCheck = defaults.double(forKey: "last_update_check")
        if let data = defaults.data(forKey: "vm_defaults"),
           let saved = try? JSONDecoder().decode(VmSettings.self, from: data) {
            defaultsForNewSystems = saved
        } else {
            defaultsForNewSystems = VmSettings()
        }
        Loc.setLanguage(language)
    }

    var locale: Locale {
        language.isEmpty ? Locale.current : Locale(identifier: language)
    }

    /// Languages of the Android app, in its order (AppPrefs.LANGUAGES).
    static let languages: [(code: String, name: String)] = [
        ("", ""),
        ("en", "English"),
        ("de", "Deutsch"),
        ("fr", "Français"),
        ("es", "Español"),
        ("pt-BR", "Português (Brasil)"),
        ("pt-PT", "Português (Portugal)"),
        ("it", "Italiano"),
        ("nl", "Nederlands"),
        ("sv", "Svenska"),
        ("nb", "Norsk bokmål"),
        ("da", "Dansk"),
        ("fi", "Suomi"),
        ("is", "Íslenska"),
        ("ga", "Gaeilge"),
        ("et", "Eesti"),
        ("lv", "Latviešu"),
        ("lt", "Lietuvių"),
        ("pl", "Polski"),
        ("cs", "Čeština"),
        ("sk", "Slovenčina"),
        ("hu", "Magyar"),
        ("ro", "Română"),
        ("bg", "Български"),
        ("el", "Ελληνικά"),
        ("hr", "Hrvatski"),
        ("sl", "Slovenščina"),
        ("mk", "Македонски"),
        ("bs", "Bosanski"),
        ("sr", "Српски"),
        ("sq", "Shqip"),
        ("cnr", "Crnogorski"),
        ("ru", "Русский"),
        ("uk", "Українська"),
        ("be", "Беларуская"),
        ("hy", "Հայերեն"),
        ("ka", "ქართული"),
        ("az", "Azərbaycanca"),
        ("kk", "Қазақша"),
        ("uz", "Oʻzbekcha"),
        ("ky", "Кыргызча"),
        ("tg", "Тоҷикӣ"),
        ("tk", "Türkmençe"),
        ("hi", "हिन्दी"),
        ("bn", "বাংলা"),
        ("ur", "اردو"),
        ("id", "Bahasa Indonesia"),
        ("ms", "Bahasa Melayu"),
        ("fil", "Filipino"),
        ("vi", "Tiếng Việt"),
        ("th", "ไทย"),
        ("my", "မြန်မာ"),
        ("zh-Hans", "简体中文"),
        ("zh-Hant", "繁體中文"),
        ("ja", "日本語"),
        ("ko", "한국어"),
        ("tr", "Türkçe"),
        ("ar", "العربية"),
        ("fa", "فارسی"),
        ("he", "עברית"),
    ]

    func languageName(_ code: String) -> String {
        AppPrefs.languages.first(where: { $0.code == code })?.name ?? code
    }
}
