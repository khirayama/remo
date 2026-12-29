import SwiftUI
import UIKit

/// Speaks a change without moving focus.
func announce(_ message: String) {
    AccessibilityNotification.Announcement(message).post()
}

/// `withAnimation` that changes at once when the user asked for less motion.
func withMotion<Result>(_ animation: Animation = .default, _ body: () throws -> Result) rethrows -> Result {
    try withAnimation(UIAccessibility.isReduceMotionEnabled ? nil : animation, body)
}

/// One sentence for a row whose parts are drawn apart; empty parts are left out.
func spokenLabel(_ parts: [String?]) -> String {
    parts.compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: tr("、"))
}

func spokenTimeRange(_ start: Date, _ end: Date?) -> String {
    guard let end else { return formatTime(start) }
    return tr("{0}から{1}まで", formatTime(start), formatTime(end))
}

/// The day and what it holds, spoken after the day changes.
func spokenDaySummary(date: Date, distance: Double, stayCount: Int, mediaCount: Int, sleep: TimeInterval) -> String {
    var parts: [String?] = [formatDayTitle(date)]
    if distance >= 1 { parts.append(formatDistance(distance)) }
    if stayCount > 0 { parts.append(tr("滞在 {0}", stayCount)) }
    if mediaCount > 0 { parts.append(tr("写真と動画 {0}件", mediaCount)) }
    if sleep > 0 { parts.append(tr("睡眠 {0}", activityDurationLabel(sleep))) }
    if parts.count == 1 { parts.append(tr("記録はありません")) }
    return spokenLabel(parts)
}

extension View {
    /// Outlines the chosen item when the user asked not to rely on color alone.
    func selectionOutline(_ selected: Bool, in shape: some InsettableShape) -> some View {
        modifier(SelectionOutline(selected: selected, shape: shape))
    }
}

private struct SelectionOutline<S: InsettableShape>: ViewModifier {
    let selected: Bool
    let shape: S
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiate

    func body(content: Content) -> some View {
        content.overlay {
            if selected && differentiate { shape.strokeBorder(RemoStyle.ink, lineWidth: 1.5).allowsHitTesting(false) }
        }
    }
}
