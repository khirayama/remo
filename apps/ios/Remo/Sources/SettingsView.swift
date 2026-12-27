import SwiftUI

struct SettingsState {
    let autoCapture: Bool
    /// Location capture itself never needs this; it only changes what the
    /// screen says about place names and relaunching.
    let isOnline: Bool
    let locationAccess: LocationAccess
    let photoAccess: Bool
    let sleepAccess: SleepData.Access
    let syncStatus: String
    let lastBackupAt: Date?
    /// Records the server refused; the backup cannot hold them until they are edited.
    let rejectedRecords: Int
    let videoClipEnabled: Bool
    let email: String?
}

struct SettingsActions {
    let onBack: () -> Void
    let onCapture: () -> Void
    let onLocationAccess: () -> Void
    let onPhotos: () -> Void
    let onSleep: () -> Void
    let onExport: () -> Void
    let onImport: () -> Void
    let onDeleteAll: () -> Void
    let onBackup: () -> Void
    let onOpenAuth: () -> Void
    let onSignOut: () -> Void
    let onDeleteAccount: () -> Void
    let onApiTokens: () -> Void
    let onVideoClip: (Bool) -> Void
}

/// Settings grouped like Android: 記録 / バックアップ / データ / 削除.
struct SettingsView: View {
    let state: SettingsState
    let actions: SettingsActions
    @State private var confirmingVideoClip = false

    private var version: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "" }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 4) {
                IconButton(systemName: "arrow.left", label: "戻る", action: actions.onBack)
                Text("設定").font(RemoFont.title).foregroundStyle(RemoStyle.ink)
                Spacer()
            }
            .padding(.horizontal, 4)
            .frame(minHeight: 64)

            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    SettingsGroup("記録") {
                        ActionRow(systemName: RemoGlyphName.place, title: "位置情報の記録", subtitle: CaptureStatusText.settingsSubtitle(isCapturing: state.autoCapture, isOnline: state.isOnline), action: actions.onCapture) {
                            Toggle("", isOn: Binding(get: { state.autoCapture }, set: { _ in actions.onCapture() }))
                                .labelsHidden()
                                .tint(RemoStyle.green)
                                // The whole row toggles, so the switch only mirrors state.
                                .allowsHitTesting(false)
                        }
                        if state.autoCapture && !state.isOnline {
                            GroupDivider()
                            Text(CaptureStatusText.offlineFooter)
                                .font(RemoFont.bodySmall)
                                .foregroundStyle(RemoStyle.inkSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                                .padding(.horizontal, 16)
                                .padding(.vertical, 12)
                        }
                        GroupDivider()
                        // Anything short of "always" still records, so it is a warning rather than an error.
                        let locationReady = state.locationAccess == .always
                        ActionRow(
                            systemName: locationReady ? "location" : "exclamationmark.triangle",
                            title: "位置情報の許可",
                            tint: locationReady ? RemoStyle.green : RemoStyle.amber,
                            subtitle: locationAccessSubtitle,
                            action: actions.onLocationAccess,
                        ) {
                            TrailingLabel(text: locationAccessLabel, emphasized: !locationReady)
                        }
                        GroupDivider()
                        ActionRow(
                            systemName: "photo.on.rectangle",
                            title: "写真と動画",
                            subtitle: state.photoAccess ? "撮影日時と位置を読み込んでいます" : "撮影日時と位置をタイムラインに表示するには許可が必要です",
                            action: actions.onPhotos,
                        ) {
                            TrailingLabel(text: state.photoAccess ? "許可済み" : "許可する", emphasized: !state.photoAccess)
                        }
                        if state.sleepAccess != .unavailable {
                            GroupDivider()
                            ActionRow(systemName: "moon", title: "睡眠", subtitle: sleepSubtitle, action: actions.onSleep) {
                                TrailingLabel(text: sleepLabel, emphasized: state.sleepAccess != .granted)
                            }
                        }
                    }

                    if let email = state.email {
                        SettingsGroup("バックアップ") {
                            ActionRow(
                                systemName: state.lastBackupAt == nil ? "icloud.and.arrow.up" : "checkmark.icloud",
                                title: state.syncStatus,
                                subtitle: state.lastBackupAt.map { "最終バックアップ \(formatBackupTime($0))" } ?? "まだバックアップされていません",
                                action: nil,
                            ) {
                                Button("今すぐ", action: actions.onBackup).buttonStyle(TextActionStyle())
                            }
                            if state.rejectedRecords > 0 {
                                GroupDivider()
                                ActionRow(
                                    systemName: "exclamationmark.triangle",
                                    title: "バックアップできない記録 \(state.rejectedRecords)件",
                                    tint: RemoStyle.amber,
                                    subtitle: "サーバーが受け付けなかった記録です。記録を編集すると再びバックアップを試みます",
                                    action: nil,
                                )
                            }
                            GroupDivider()
                            let toggleVideoClip = { if state.videoClipEnabled { actions.onVideoClip(false) } else { confirmingVideoClip = true } }
                            ActionRow(systemName: "video", title: "動画も低解像度でバックアップ", subtitle: "Wi-Fi接続時に、先頭60秒までを音声つきでクラウドへ保存します", action: toggleVideoClip) {
                                Toggle("", isOn: Binding(get: { state.videoClipEnabled }, set: { _ in toggleVideoClip() }))
                                    .labelsHidden()
                                    .tint(RemoStyle.green)
                                    .allowsHitTesting(false)
                            }
                            GroupDivider()
                            ActionRow(systemName: "person", title: email, subtitle: "ログイン中", action: nil)
                            GroupDivider()
                            ActionRow(systemName: "key", title: "AIツールとの接続（MCP）", subtitle: "バックアップした滞在・移動・写真をAIツールから読み取れるようにします", action: actions.onApiTokens) { RowChevron() }
                            GroupDivider()
                            ActionRow(systemName: "rectangle.portrait.and.arrow.right", title: "ログアウト", action: actions.onSignOut)
                        }
                    } else {
                        BackupSignInCard(onOpenAuth: actions.onOpenAuth)
                    }

                    SettingsGroup("データ") {
                        ActionRow(systemName: "square.and.arrow.up", title: "JSONをエクスポート", subtitle: "期間を指定して位置と写真の情報、許可している場合は睡眠を書き出します", action: actions.onExport) { RowChevron() }
                        GroupDivider()
                        ActionRow(systemName: "square.and.arrow.down", title: "JSONをインポート", subtitle: "書き出したファイルから記録を読み込みます", action: actions.onImport) { RowChevron() }
                    }

                    SettingsGroup("削除") {
                        ActionRow(systemName: "trash", title: "すべての記録を削除", tint: RemoStyle.danger, action: actions.onDeleteAll)
                        if state.email != nil {
                            GroupDivider()
                            ActionRow(systemName: "person.badge.minus", title: "アカウントを削除", tint: RemoStyle.danger, action: actions.onDeleteAccount)
                        }
                    }

                    Text("Remo \(version)\n記録は端末に保存されます。ログイン中は、記録と、写真・動画の縮小画像をバックアップします")
                        .font(RemoFont.bodySmall)
                        .foregroundStyle(RemoStyle.inkTertiary)
                        .multilineTextAlignment(.center)
                        .lineSpacing(3)
                        .frame(maxWidth: .infinity)
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 32)
            }
        }
        .background(RemoStyle.background.ignoresSafeArea())
        .alert("動画をバックアップしますか？", isPresented: $confirmingVideoClip) {
            Button("オンにする") { actions.onVideoClip(true) }
            Button("キャンセル", role: .cancel) {}
        } message: {
            Text("動画の先頭60秒までを、低解像度で音声も含めてクラウドへ保存します。周りの会話なども残ります。Wi-Fi接続時だけ送信し、元の動画は送信しません。オフにしても保存済みの動画は残り、タイムラインの記録を削除すると消えます。")
        }
    }

    private var locationAccessSubtitle: String {
        switch state.locationAccess {
        case .always: "常に許可されています。アプリを閉じている間も記録できます"
        case .whileInUse: "「常に許可」になっていません。アプリが終了された後や端末の再起動後は、Remoを開くまで記録が止まります"
        case .approximate: "「正確な位置情報」がオフです。滞在や移動を正しく記録するにはオンにしてください"
        case .none: "位置情報が許可されていません。記録するには許可が必要です"
        }
    }

    private var locationAccessLabel: String {
        switch state.locationAccess {
        case .always: "許可済み"
        case .whileInUse: "常に許可する"
        case .approximate: "正確にする"
        case .none: "許可する"
        }
    }

    private var sleepSubtitle: String {
        switch state.sleepAccess {
        case .granted: "ヘルスケアの睡眠をタイムラインに表示し、ログイン中はバックアップしています"
        case .noData: "睡眠を読み取れません。ヘルスケアに睡眠の記録がないか、Remoへの共有がオフになっています"
        case .notRequested, .unavailable: "ヘルスケアの睡眠をタイムラインに表示します。許可するとログイン中はバックアップも行います"
        }
    }

    private var sleepLabel: String {
        switch state.sleepAccess {
        case .granted: "許可済み"
        case .noData: "確認する"
        case .notRequested, .unavailable: "許可する"
        }
    }
}

private struct TrailingLabel: View {
    let text: String
    let emphasized: Bool

    var body: some View {
        Text(text).font(RemoFont.labelLarge).foregroundStyle(emphasized ? RemoStyle.green : RemoStyle.inkTertiary)
    }
}

private struct SettingsGroup<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content

    init(_ title: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionLabel(title).padding(.leading, 4)
            VStack(spacing: 0) { content }
                .background(RemoStyle.surface)
                .clipShape(RoundedRectangle(cornerRadius: RemoRadius.large, style: .continuous))
        }
    }
}

private struct BackupSignInCard: View {
    let onOpenAuth: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionLabel("バックアップ").padding(.leading, 4)
            VStack(alignment: .leading, spacing: 16) {
                HStack(alignment: .top, spacing: 16) {
                    Image(systemName: "icloud.and.arrow.up").font(.system(size: 20)).foregroundStyle(RemoStyle.green).frame(width: 24, height: 24)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("クラウドにバックアップ").font(RemoFont.titleSmall).foregroundStyle(RemoStyle.ink)
                        Text("ログインすると記録と、写真・動画の縮小画像をバックアップします。元の写真と動画は送信しません。").font(RemoFont.bodySmall).foregroundStyle(RemoStyle.inkSecondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
                Button("ログイン・新規登録", action: onOpenAuth).buttonStyle(PrimaryButtonStyle())
            }
            .padding(16)
            .background(RemoStyle.surface, in: RoundedRectangle(cornerRadius: RemoRadius.large, style: .continuous))
        }
    }
}

/// Date range chooser shown before writing a JSON export.
struct ExportRangeSheet: View {
    @Binding var startDate: Date
    @Binding var endDate: Date
    /// Location and media counts for a date range.
    let count: (Date, Date) -> (locations: Int, photos: Int)
    let onExport: () -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var editing: Field?

    enum Field: Identifiable { case start, end; var id: Self { self } }

    private var invalid: Bool { startDate > endDate }

    var body: some View {
        let counts = count(startDate, endDate)
        VStack(alignment: .leading, spacing: 0) {
            Text("JSONをエクスポート").font(RemoFont.dialogTitle).foregroundStyle(RemoStyle.ink).padding(.bottom, 16)
            VStack(spacing: 8) {
                DateField(label: "開始日", value: startDate) { editing = .start }
                DateField(label: "終了日", value: endDate) { editing = .end }
            }
            Text(invalid ? "終了日は開始日以降にしてください" : "位置 \(counts.locations)件 · 写真と動画 \(counts.photos)件")
                .font(RemoFont.bodySmall)
                .foregroundStyle(invalid ? RemoStyle.danger : RemoStyle.inkSecondary)
                .padding(.top, 12)
                .padding(.leading, 4)
            HStack(spacing: 8) {
                Spacer()
                Button("キャンセル") { dismiss() }.buttonStyle(TextActionStyle())
                Button("書き出す") { dismiss(); onExport() }.buttonStyle(TextActionStyle()).disabled(invalid)
            }
            .padding(.top, 20)
        }
        .padding(.horizontal, 24)
        .padding(.top, 28)
        .padding(.bottom, 12)
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        .presentationDetents(dynamicTypeSize.isAccessibilitySize ? [.large] : [.height(330)])
        .presentationCornerRadius(RemoRadius.extraLarge)
        .presentationBackground(RemoStyle.surface)
        .sheet(item: $editing) { field in
            RemoDatePickerSheet(initial: field == .start ? startDate : endDate) { value in
                if field == .start { startDate = value } else { endDate = value }
            }
        }
    }
}

private struct DateField: View {
    let label: String
    let value: Date
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack {
                VStack(alignment: .leading, spacing: 0) {
                    Text(label).font(RemoFont.labelMedium).foregroundStyle(RemoStyle.inkSecondary)
                    Text(formatDate(value)).font(RemoFont.bodyLarge).foregroundStyle(RemoStyle.ink)
                }
                Spacer()
                Image(systemName: "calendar").font(.system(size: 17)).foregroundStyle(RemoStyle.inkSecondary)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .background(RemoStyle.surfaceMuted, in: RoundedRectangle(cornerRadius: RemoRadius.medium, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityHint("\(label)を変更")
    }
}
