import SwiftUI
import UIKit

/// Design tokens mirrored from Android's `AppColors` (the source of truth).
/// Deep forest green carries the brand; the mint from the launcher mark is
/// reserved for small "live" accents. Movement, stays and photos each own one
/// hue so the map and the timeline read the same way.
enum RemoStyle {
    static let background = Color(light: 0xF4F5F1, dark: 0x0F1512)
    static let surface = Color(light: 0xFFFFFF, dark: 0x18201C)
    static let surfaceMuted = Color(light: 0xF0F2EE, dark: 0x222C27)
    static let outline = Color(light: 0xE2E7E1, dark: 0x2C3832)
    static let outlineStrong = Color(light: 0xC9D2C9, dark: 0x46564D)

    static let ink = Color(light: 0x14291F, dark: 0xE6ECE7)
    static let inkSecondary = Color(light: 0x55635A, dark: 0xB6C1B9)
    static let inkTertiary = Color(light: 0x647068, dark: 0x8D9A91)

    static let green = Color(light: 0x2F5A45, dark: 0x86D3A9)
    /// Text and icons on a `green` fill.
    static let onGreen = Color(light: 0xFFFFFF, dark: 0x0F2A1D)
    static let greenContainer = Color(light: 0xDFECE2, dark: 0x264536)
    static let onGreenContainer = Color(light: 0x16352A, dark: 0xCFE9D8)
    static let mint = Color(hex: 0x1FCFA8)

    static let teal = Color(light: 0x0E8577, dark: 0x58CBB9)
    static let tealDark = Color(light: 0x085E54, dark: 0xA0EBDE)
    static let tealContainer = Color(light: 0xD9F0EB, dark: 0x173F39)
    static let amber = Color(light: 0x9E6A2C, dark: 0xE3B578)
    static let amberContainer = Color(light: 0xF5EADB, dark: 0x47361E)
    static let indigo = Color(light: 0x4A5A9E, dark: 0xAAB6F0)
    static let indigoContainer = Color(light: 0xE3E7F6, dark: 0x2A3157)

    static let danger = Color(light: 0xB3261E, dark: 0xF2B8B5)
    static let dangerContainer = Color(light: 0xFBEAE8, dark: 0x5C2420)

    // The sign-in hero is dark in both appearances.
    static let night = Color(light: 0x10261D, dark: 0x0B1410)
    static let onNight = Color(hex: 0xF2F5F0)
    static let onNightMuted = Color(hex: 0xF2F5F0).opacity(0.7)
}

/// Colors drawn on the map. They follow the appearance like the rest of the
/// app: lighter marks keep their contrast on the dark map.
enum RemoMapColor {
    static let route = UIColor(light: 0x0E8577, dark: 0x58CBB9)
    static let focusRoute = UIColor(light: 0x085E54, dark: 0xA0EBDE)
    static let stay = UIColor(light: 0x2F5A45, dark: 0x86D3A9)
    /// A tint of the route's hue that sits quietly on top of the line: lighter on light maps, darker on dark ones.
    static let routeChevron = UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? focusRoute.resolvedColor(with: traits).mixed(with: UIColor(hex: 0x0F1512), amount: 0.6)
            : route.resolvedColor(with: traits).mixed(with: .white, amount: 0.6)
    }

    /// The route color at a point whose opacity is `alpha`: it deepens toward the
    /// focus tone as it strengthens, so the line reads from faint to strong.
    static func route(alpha: CGFloat) -> UIColor {
        UIColor { route.resolvedColor(with: $0).mixed(with: focusRoute.resolvedColor(with: $0), amount: alpha).withAlphaComponent(alpha) }
    }
}

extension Color {
    init(hex: UInt32) {
        self.init(red: Double((hex >> 16) & 0xFF) / 255, green: Double((hex >> 8) & 0xFF) / 255, blue: Double(hex & 0xFF) / 255)
    }

    /// A color that follows the system appearance.
    init(light: UInt32, dark: UInt32) {
        self.init(uiColor: UIColor(light: light, dark: dark))
    }
}

extension UIColor {
    /// A color that follows the system appearance.
    convenience init(light: UInt32, dark: UInt32) {
        self.init { $0.userInterfaceStyle == .dark ? UIColor(hex: dark) : UIColor(hex: light) }
    }
}

extension UIColor {
    convenience init(hex: UInt32, alpha: CGFloat = 1) {
        self.init(red: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
    }

    /// This color blended toward `other` by `amount` (0 to 1), channel by channel.
    func mixed(with other: UIColor, amount: CGFloat) -> UIColor {
        var (r1, g1, b1, a1): (CGFloat, CGFloat, CGFloat, CGFloat) = (0, 0, 0, 0)
        var (r2, g2, b2, a2): (CGFloat, CGFloat, CGFloat, CGFloat) = (0, 0, 0, 0)
        getRed(&r1, green: &g1, blue: &b1, alpha: &a1)
        other.getRed(&r2, green: &g2, blue: &b2, alpha: &a2)
        let t = min(1, max(0, amount))
        return UIColor(red: r1 + (r2 - r1) * t, green: g1 + (g2 - g1) * t, blue: b1 + (b2 - b1) * t, alpha: a1 + (a2 - a1) * t)
    }
}

/// The roles of Android's `RemoTypography`, set on iOS text styles so text
/// follows the user's Dynamic Type size. At the default size each style is
/// within 2pt of the Android sp value (14sp has no text style; it becomes 15pt).
/// Everything is set in the system gothic (sans) face; headings get their
/// hierarchy from weight.
enum RemoFont {
    static let display = Font.system(.title, weight: .bold)
    static let headline = Font.system(.title2, weight: .bold)
    static let title = Font.system(.title3, weight: .bold)
    static let titleMedium = Font.system(.callout, weight: .semibold)
    static let dialogTitle = Font.system(.headline, weight: .semibold)
    static let titleSmall = Font.system(.subheadline, weight: .semibold)
    static let bodyLarge = Font.system(.callout)
    static let bodyMedium = Font.system(.subheadline)
    static let bodySmall = Font.system(.caption)
    static let labelLarge = Font.system(.subheadline, weight: .medium)
    static let labelMedium = Font.system(.caption, weight: .medium)
    static let labelSmall = Font.system(.caption2, weight: .medium)
}

/// Corner radii matching Android's `RemoShapes`.
enum RemoRadius {
    static let extraSmall: CGFloat = 6
    static let small: CGFloat = 8
    static let medium: CGFloat = 12
    static let large: CGFloat = 16
    static let extraLarge: CGFloat = 28
}

// MARK: - Shared components

/// Circular tinted badge used for timeline kinds, settings and empty states.
struct IconBadge: View {
    let systemName: String
    let tint: Color
    let container: Color
    var size: CGFloat = 32
    var iconSize: CGFloat = 18

    var body: some View {
        RemoGlyph(name: systemName, size: iconSize)
            .foregroundStyle(tint)
            .frame(width: size, height: size)
            .background(container, in: Circle())
            .accessibilityHidden(true)
    }
}

/// Glyphs Android draws from Material icons that SF Symbols lacks an equivalent for.
enum RemoGlyphName {
    static let place = "remo.place"
}

/// An icon at a Material-like optical size: SF Symbols, or a bundled Material glyph.
struct RemoGlyph: View {
    let name: String
    let size: CGFloat
    var weight: Font.Weight = .medium

    var body: some View {
        // Always beside text that says what it stands for.
        Group {
            if name == RemoGlyphName.place {
                Image("Place").renderingMode(.template).resizable().scaledToFit().frame(width: size, height: size)
            } else {
                Image(systemName: name).font(.system(size: size * 0.84, weight: weight)).frame(width: size, height: size)
            }
        }
        .accessibilityHidden(true)
    }
}

/// 48pt floating control drawn on top of the map.
struct MapControlButton: View {
    let systemName: String
    let label: String
    var enabled = true
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 20, weight: .regular))
                .foregroundStyle(RemoStyle.ink)
                .frame(width: 48, height: 48)
                .background(RemoStyle.surface, in: Circle())
                .shadow(color: .black.opacity(0.18), radius: 3, y: 1.5)
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.6)
        .accessibilityLabel(label)
    }
}

/// 36×4 grab bar with 10/6pt breathing room.
struct SheetHandle: View {
    /// Where the handle is a control, it needs 3:1 against the sheet.
    var color = RemoStyle.outlineStrong

    var body: some View {
        Capsule()
            .fill(color)
            .frame(width: 36, height: 4)
            .frame(maxWidth: .infinity)
            .padding(.top, 10)
            .padding(.bottom, 6)
            .accessibilityHidden(true)
    }
}

struct SectionLabel: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text).font(RemoFont.labelLarge).foregroundStyle(RemoStyle.inkSecondary)
            .accessibilityAddTraits(.isHeader)
    }
}

/// A 56pt list row: 24pt icon, title and optional subtitle, optional trailing view.
struct ActionRow<Trailing: View>: View {
    let systemName: String
    let title: String
    var tint: Color = RemoStyle.green
    var subtitle: String?
    var action: (() -> Void)?
    @ViewBuilder var trailing: Trailing

    var body: some View {
        let content = HStack(spacing: 16) {
            RemoGlyph(name: systemName, size: 24, weight: .regular)
                .foregroundStyle(tint)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(RemoFont.bodyLarge).foregroundStyle(tint == RemoStyle.danger ? RemoStyle.danger : RemoStyle.ink)
                if let subtitle {
                    Text(subtitle).font(RemoFont.bodySmall).foregroundStyle(RemoStyle.inkSecondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
            trailing
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(minHeight: 56)
        .contentShape(Rectangle())

        if let action {
            Button(action: action) { content }.buttonStyle(RowButtonStyle())
        } else {
            content
        }
    }
}

extension ActionRow where Trailing == EmptyView {
    init(systemName: String, title: String, tint: Color = RemoStyle.green, subtitle: String? = nil, action: (() -> Void)?) {
        self.init(systemName: systemName, title: title, tint: tint, subtitle: subtitle, action: action) { EmptyView() }
    }
}

/// Pressed state for full-width rows, like a Material ripple.
struct RowButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.background(configuration.isPressed ? RemoStyle.ink.opacity(0.06) : .clear)
    }
}

/// Divider inset to the text column of an `ActionRow`.
struct GroupDivider: View {
    var body: some View {
        Rectangle().fill(RemoStyle.outline).frame(height: 1).padding(.leading, 56)
    }
}

struct RowChevron: View {
    var body: some View {
        Image(systemName: "chevron.right").font(.system(size: 14, weight: .medium)).foregroundStyle(RemoStyle.inkTertiary).frame(width: 20)
            .accessibilityHidden(true)
    }
}

/// Filled 48pt primary button.
struct PrimaryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(RemoFont.labelLarge)
            .foregroundStyle(isEnabled ? RemoStyle.onGreen : RemoStyle.ink.opacity(0.38))
            .frame(maxWidth: .infinity)
            .frame(minHeight: 48)
            .background(isEnabled ? RemoStyle.green : RemoStyle.ink.opacity(0.12), in: Capsule())
            .opacity(configuration.isPressed ? 0.85 : 1)
    }
}

/// Text-only button, Material `TextButton`.
struct TextActionStyle: ButtonStyle {
    var color: Color = RemoStyle.green
    @Environment(\.isEnabled) private var isEnabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(RemoFont.labelLarge)
            .foregroundStyle(isEnabled ? color : RemoStyle.inkTertiary)
            .padding(.horizontal, 12)
            .frame(minHeight: 40)
            .background(configuration.isPressed ? color.opacity(0.1) : .clear, in: Capsule())
            .contentShape(TapArea())
    }
}

/// 48pt round icon button without a container (Material `IconButton`).
struct IconButton: View {
    let systemName: String
    let label: String
    var tint: Color = RemoStyle.ink
    var enabled = true
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 19, weight: .medium))
                .foregroundStyle(enabled ? tint : RemoStyle.outlineStrong)
                .frame(width: 48, height: 48)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .accessibilityLabel(label)
    }
}

/// Reaches the 44pt a finger needs, for a control drawn smaller than that.
struct TapArea: Shape {
    func path(in rect: CGRect) -> Path {
        Path(rect.insetBy(dx: 0, dy: min(0, (rect.height - 44) / 2)))
    }
}

/// Transient message pinned to the bottom of the screen, like a Material snackbar.
struct Snackbar: View {
    let message: String
    var body: some View {
        Text(message)
            .font(RemoFont.bodyMedium)
            // `ink` turns light in the dark appearance, so the text turns with it.
            .foregroundStyle(RemoStyle.surface)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
            .background(RemoStyle.ink, in: RoundedRectangle(cornerRadius: RemoRadius.medium, style: .continuous))
            .shadow(color: .black.opacity(0.18), radius: 6, y: 3)
            .padding(16)
            .transition(.move(edge: .bottom).combined(with: .opacity))
    }
}

/// Graphical date picker bound to the app's day values. Future days cannot be chosen.
struct RemoDatePickerSheet: View {
    let initial: Date
    let onConfirm: (Date) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var value: Date

    init(initial: Date, onConfirm: @escaping (Date) -> Void) {
        self.initial = initial
        self.onConfirm = onConfirm
        _value = State(initialValue: initial)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(tr("日付を選択")).font(RemoFont.labelLarge).foregroundStyle(RemoStyle.inkSecondary).padding(.horizontal, 24).padding(.top, 24)
                .accessibilityAddTraits(.isHeader)
            Text(formatDate(value)).font(RemoFont.headline).foregroundStyle(RemoStyle.ink).padding(.horizontal, 24).padding(.top, 8)
            DatePicker(tr("日付"), selection: $value, in: ...Date(), displayedComponents: .date)
                .datePickerStyle(.graphical)
                .labelsHidden()
                .tint(RemoStyle.green)
                .environment(\.locale, RemoFormat.locale)
                .environment(\.calendar, RemoFormat.calendar)
                .padding(.horizontal, 12)
            HStack(spacing: 8) {
                Spacer()
                Button(tr("キャンセル")) { dismiss() }.buttonStyle(TextActionStyle())
                Button(tr("決定")) { onConfirm(RemoFormat.calendar.startOfDay(for: value)); dismiss() }.buttonStyle(TextActionStyle()).keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 12)
        }
        // The calendar has a fixed size, and so does the sheet around it.
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        .background(RemoStyle.surface)
        .onEscapeKey { dismiss() }
        .presentationDetents([.height(560)])
        .presentationCornerRadius(RemoRadius.extraLarge)
        .presentationBackground(RemoStyle.surface)
    }
}

// MARK: - Formatting (matching Android's formatters)

enum RemoFormat {
    static var locale: Locale { Locale(identifier: Preferences.shared.language == .en ? "en_US" : "ja_JP") }
    /// Addresses are put together the Japanese way, in every language.
    static let addressLocale = Locale(identifier: "ja_JP")
    /// Follows the system time zone: these live as long as the app, which can
    /// be carried into another zone.
    static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.locale = Locale(identifier: "ja_JP")
        calendar.timeZone = .autoupdatingCurrent
        return calendar
    }()

    static func formatter(_ format: String) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.calendar = calendar
        formatter.timeZone = .autoupdatingCurrent
        formatter.dateFormat = format
        return formatter
    }

    /// The Japanese pattern is the key of the English one, like any other text.
    static func string(_ pattern: String, _ date: Date) -> String {
        let localized = tr(pattern)
        let key = "\(locale.identifier)|\(localized)" as NSString
        if let cached = formatters.object(forKey: key) { return cached.string(from: date) }
        let formatter = formatter(localized)
        formatters.setObject(formatter, forKey: key)
        return formatter.string(from: date)
    }

    private static let formatters = NSCache<NSString, DateFormatter>()

    static let time = formatter("HH:mm")
    static let dayNumber = formatter("d")
}

/// The start, in `calendar`'s zone, of the calendar day `date` fell on in
/// `zone`. A selected day stays the same day when the time zone moves, instead
/// of sliding to a neighbour; it never ends up after today.
func sameCalendarDay(_ date: Date, from zone: TimeZone, calendar: Calendar = .current, now: Date = Date()) -> Date {
    var previous = Calendar(identifier: .gregorian)
    previous.timeZone = zone
    var next = Calendar(identifier: .gregorian)
    next.timeZone = calendar.timeZone
    let components = previous.dateComponents([.year, .month, .day], from: date)
    guard let moved = next.date(from: components) else { return calendar.startOfDay(for: date) }
    return min(next.startOfDay(for: moved), next.startOfDay(for: now))
}

/// "9月1日（火）" or "Tue, Sep 1"
func formatDayTitle(_ date: Date) -> String { RemoFormat.string("M月d日（E）", date) }
/// "2026年9月1日（火）" or "Tue, Sep 1, 2026"
func formatDate(_ date: Date) -> String { RemoFormat.string("yyyy年M月d日（E）", date) }
func formatTime(_ date: Date) -> String { RemoFormat.time.string(from: date) }
func formatDayTime(_ date: Date) -> String { RemoFormat.string("M月d日（E） HH:mm", date) }
func formatDateTime(_ date: Date) -> String { RemoFormat.string("yyyy年M月d日 HH:mm", date) }
func formatBackupTime(_ date: Date) -> String { RemoFormat.string("M月d日 HH:mm", date) }

/// "2026年 · 今日" — the year plus a relative hint for recent days.
func formatDaySubtitle(_ date: Date, now: Date = Date()) -> String {
    let calendar = RemoFormat.calendar
    let year = tr("{0}年", calendar.component(.year, from: date))
    if calendar.isDate(date, inSameDayAs: now) { return tr("{0} · 今日", year) }
    if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(date, inSameDayAs: yesterday) { return tr("{0} · 昨日", year) }
    return year
}

func activityDurationLabel(_ duration: TimeInterval) -> String {
    if duration < 60 { return tr("1分未満") }
    let minutes = Int(duration / 60)
    let hours = minutes / 60
    let remainder = minutes % 60
    guard hours > 0 else { return tr("{0}分", minutes) }
    return remainder > 0 ? tr("{0}時間{1}分", hours, remainder) : tr("{0}時間", hours)
}

func formatDistance(_ distance: Double?) -> String {
    guard let distance, distance.isFinite else { return tr("距離不明") }
    return distance < 1_000 ? "\(Int(distance)) m" : String(format: "%.1f km", distance / 1_000)
}

func mediaCountLabel(_ log: LogEntry) -> String {
    log.mediaType == .video ? tr("動画 {0}本", log.photoCount) : tr("写真 {0}枚", log.photoCount)
}

func mediaSummary(photoCount: Int, videoCount: Int) -> String {
    let summary = [photoCount > 0 ? tr("写真 {0}枚", photoCount) : nil, videoCount > 0 ? tr("動画 {0}本", videoCount) : nil].compactMap { $0 }.joined(separator: " · ")
    return summary.isEmpty ? tr("メディアなし") : summary
}

func mediaSummary(_ logs: [LogEntry]) -> String {
    mediaSummary(
        photoCount: logs.filter { $0.mediaType != .video }.reduce(0) { $0 + $1.photoCount },
        videoCount: logs.filter { $0.mediaType == .video }.reduce(0) { $0 + $1.photoCount },
    )
}

func formatCoordinates(_ log: LogEntry) -> String { formatCoordinates(latitude: log.latitude, longitude: log.longitude) }
func formatCoordinates(latitude: Double?, longitude: Double?) -> String {
    guard hasUsableCoordinates(latitude, longitude), let latitude, let longitude else { return tr("位置情報なし") }
    return String(format: "%.5f, %.5f", latitude, longitude)
}

// MARK: - Large text

extension View {
    /// Keeps a text to `lines` lines at the usual sizes. At the accessibility
    /// sizes it wraps instead of being cut off.
    func textLines(_ lines: Int) -> some View { modifier(TextLines(lines: lines)) }
}

private struct TextLines: ViewModifier {
    let lines: Int
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    func body(content: Content) -> some View {
        content.lineLimit(dynamicTypeSize.isAccessibilitySize ? lines * 4 : lines)
    }
}
