import XCTest
@testable import Remo

final class PreferencesTests: XCTestCase {
    private let suite = "remo.tests.preferences"
    private var defaults: UserDefaults!

    override func setUp() {
        defaults = UserDefaults(suiteName: suite)
        defaults.removePersistentDomain(forName: suite)
    }

    override func tearDown() { defaults.removePersistentDomain(forName: suite) }

    func testKeepsTheChoiceOnTheDevice() {
        Preferences(defaults: defaults).choose(DisplaySettings(theme: .dark), accountID: nil)
        XCTAssertEqual(Preferences(defaults: defaults).chosen, DisplaySettings(theme: .dark))
    }

    func testTakesOverTheAccountsSettingsAndReturnsWhatItLacks() {
        let preferences = Preferences(defaults: defaults)
        preferences.choose(DisplaySettings(theme: .dark, language: .ja), accountID: nil)
        let missing = preferences.settle(with: DisplaySettings(language: .en), accountID: "a")
        XCTAssertEqual(preferences.chosen, DisplaySettings(theme: .dark, language: .en))
        XCTAssertEqual(missing, DisplaySettings(theme: .dark))
    }

    func testAnUnsavedChoiceWinsForItsAccountOnly() {
        let preferences = Preferences(defaults: defaults)
        preferences.choose(DisplaySettings(theme: .dark), accountID: "a")
        let account = DisplaySettings(theme: .light, language: .ja)
        XCTAssertEqual(preferences.settle(with: account, accountID: "a"), DisplaySettings(theme: .dark))
        preferences.markSaved(DisplaySettings(theme: .dark))
        XCTAssertTrue(preferences.settle(with: account, accountID: "a").isEmpty)
        XCTAssertEqual(preferences.theme, .light)

        preferences.choose(DisplaySettings(theme: .dark), accountID: "a")
        XCTAssertTrue(preferences.settle(with: account, accountID: "b").isEmpty)
        XCTAssertEqual(preferences.theme, .light)
    }

    func testTranslatesAndFormatsDates() {
        let date = RemoFormat.calendar.date(from: DateComponents(year: 2026, month: 9, day: 1, hour: 8, minute: 31))!
        let chosen = Preferences.shared.chosen
        defer { Preferences.shared.choose(chosen, accountID: nil) }
        Preferences.shared.choose(DisplaySettings(language: .en), accountID: nil)
        XCTAssertEqual(tr("設定"), "Settings")
        XCTAssertEqual(formatDate(date), "Tue, Sep 1, 2026")
        XCTAssertEqual(formatBackupTime(date), "Sep 1 08:31")
        Preferences.shared.choose(DisplaySettings(language: .ja), accountID: nil)
        XCTAssertEqual(tr("設定"), "設定")
        XCTAssertEqual(formatDate(date), "2026年9月1日（火）")
    }
}
