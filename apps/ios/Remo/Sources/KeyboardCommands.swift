import SwiftUI

/// What the hardware keyboard can do on the home screen right now. An action is
/// nil while it is not available: the menu item and its shortcut are disabled.
struct HomeCommands: Equatable {
    /// What the actions depend on. The menu is rebuilt only when this or an
    /// action's availability changes, not on every frame of a replay.
    var state = ""
    var previousDay: (() -> Void)?
    var nextDay: (() -> Void)?
    var previousWeek: (() -> Void)?
    var nextWeek: (() -> Void)?
    var today: (() -> Void)?
    var showDay: (() -> Void)?
    var showAll: (() -> Void)?
    var settings: (() -> Void)?
    var zoomIn: (() -> Void)?
    var zoomOut: (() -> Void)?

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.state == rhs.state && lhs.available == rhs.available }

    private var available: [Bool] {
        [previousDay, nextDay, previousWeek, nextWeek, today, showDay, showAll, settings, zoomIn, zoomOut].map { $0 != nil }
    }
}

/// The day `days` away from `date`, never after today; nil when that is `date` itself.
func steppedDay(from date: Date, by days: Int, now: Date = Date(), calendar: Calendar = RemoFormat.calendar) -> Date? {
    guard let moved = calendar.date(byAdding: .day, value: days, to: date) else { return nil }
    let next = min(calendar.startOfDay(for: moved), calendar.startOfDay(for: now))
    return next == calendar.startOfDay(for: date) ? nil : next
}

private struct HomeCommandsKey: FocusedValueKey {
    typealias Value = HomeCommands
}

extension FocusedValues {
    var homeCommands: HomeCommands? {
        get { self[HomeCommandsKey.self] }
        set { self[HomeCommandsKey.self] = newValue }
    }
}

/// What Esc closes: the screens, sheets and bars that are open, topmost last.
/// Esc is one app-wide command, so that it closes exactly the topmost of them.
@MainActor
final class EscapeStack: ObservableObject {
    static let shared = EscapeStack()

    final class Entry {
        var action: () -> Void = {}
    }

    @Published private(set) var entries: [Entry] = []

    func push(_ entry: Entry) {
        remove(entry)
        entries.append(entry)
    }

    func remove(_ entry: Entry) { entries.removeAll { $0 === entry } }

    func escape() { entries.last?.action() }
}

extension View {
    /// Closes this view, or the alert `active` stands for, with Esc while it is
    /// the topmost one. Pass an empty action where it must stay open, so Esc
    /// does not close what is under it.
    func onEscapeKey(when active: Bool = true, _ action: @escaping () -> Void) -> some View { modifier(EscapeKey(active: active, action: action)) }
}

private struct EscapeKey: ViewModifier {
    let active: Bool
    let action: () -> Void
    @State private var entry = EscapeStack.Entry()

    func body(content: Content) -> some View {
        entry.action = action
        return content
            .onAppear { if active { EscapeStack.shared.push(entry) } }
            .onChange(of: active) { _, active in
                if active { EscapeStack.shared.push(entry) } else { EscapeStack.shared.remove(entry) }
            }
            .onDisappear { EscapeStack.shared.remove(entry) }
    }
}

struct RemoCommands: Commands {
    @FocusedValue(\.homeCommands) private var commands
    @ObservedObject private var escape = EscapeStack.shared

    var body: some Commands {
        CommandGroup(replacing: .appSettings) {
            item(tr("設定"), ",", action: commands?.settings)
        }
        CommandMenu(tr("タイムライン")) {
            item(tr("前の日"), .leftArrow, action: commands?.previousDay)
            item(tr("次の日"), .rightArrow, action: commands?.nextDay)
            item(tr("前の週"), .leftArrow, [.command, .option], action: commands?.previousWeek)
            item(tr("次の週"), .rightArrow, [.command, .option], action: commands?.nextWeek)
            item(tr("今日"), "t", action: commands?.today)
            Divider()
            item(tr("日ごと"), "1", action: commands?.showDay)
            item(tr("すべて"), "2", action: commands?.showAll)
            Divider()
            item(tr("地図を拡大"), "+", action: commands?.zoomIn)
            item(tr("地図を縮小"), "-", action: commands?.zoomOut)
            Divider()
            Button(tr("閉じる")) { escape.escape() }
                .keyboardShortcut(.escape, modifiers: [])
                .disabled(escape.entries.isEmpty)
        }
    }

    private func item(_ title: String, _ key: KeyEquivalent, _ modifiers: EventModifiers = .command, action: (() -> Void)?) -> some View {
        Button(title) { action?() }
            .keyboardShortcut(key, modifiers: modifiers)
            .disabled(action == nil)
    }
}
