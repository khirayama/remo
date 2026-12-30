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
    let onChangeEmail: () -> Void
    let onChangePassword: () -> Void
    let onDisplaySettings: (DisplaySettings) -> Void
    let onApiTokens: () -> Void
    let onVideoClip: (Bool) -> Void
}

/// Settings grouped like Android: 記録 / バックアップ / アカウント / 表示 / データ / 削除.
struct SettingsView: View {
    let state: SettingsState
    let actions: SettingsActions
    @State private var confirmingVideoClip = false
    @State private var showingLicenses = false
    private let preferences = Preferences.shared

    private var version: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "" }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 4) {
                IconButton(systemName: "arrow.left", label: tr("戻る"), action: actions.onBack)
                Text(tr("設定")).font(RemoFont.title).foregroundStyle(RemoStyle.ink)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
            }
            .padding(.horizontal, 4)
            .frame(minHeight: 64)

            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    SettingsGroup(tr("記録")) {
                        ActionRow(systemName: RemoGlyphName.place, title: tr("位置情報の記録"), subtitle: CaptureStatusText.settingsSubtitle(isCapturing: state.autoCapture, isOnline: state.isOnline), action: actions.onCapture) {
                            Toggle("", isOn: Binding(get: { state.autoCapture }, set: { _ in actions.onCapture() }))
                                .labelsHidden()
                                .tint(RemoStyle.green)
                                // The whole row toggles, so the switch only mirrors state.
                                .allowsHitTesting(false)
                                .accessibilityHidden(true)
                        }
                        .accessibilityValue(state.autoCapture ? tr("オン") : tr("オフ"))
                        .accessibilityAddTraits(.isToggle)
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
                            title: tr("位置情報の許可"),
                            tint: locationReady ? RemoStyle.green : RemoStyle.amber,
                            subtitle: locationAccessSubtitle,
                            action: actions.onLocationAccess,
                        ) {
                            TrailingLabel(text: locationAccessLabel, emphasized: !locationReady)
                        }
                        GroupDivider()
                        ActionRow(
                            systemName: "photo.on.rectangle",
                            title: tr("写真と動画"),
                            subtitle: state.photoAccess ? tr("撮影日時と位置を読み込んでいます") : tr("撮影日時と位置をタイムラインに表示するには許可が必要です"),
                            action: actions.onPhotos,
                        ) {
                            TrailingLabel(text: state.photoAccess ? tr("許可済み") : tr("許可する"), emphasized: !state.photoAccess)
                        }
                        if state.sleepAccess != .unavailable {
                            GroupDivider()
                            ActionRow(systemName: "moon", title: tr("睡眠"), subtitle: sleepSubtitle, action: actions.onSleep) {
                                TrailingLabel(text: sleepLabel, emphasized: state.sleepAccess != .granted)
                            }
                        }
                    }

                    if let email = state.email {
                        SettingsGroup(tr("バックアップ")) {
                            ActionRow(
                                systemName: state.lastBackupAt == nil ? "icloud.and.arrow.up" : "checkmark.icloud",
                                title: state.syncStatus,
                                subtitle: state.lastBackupAt.map { tr("最終バックアップ {0}", formatBackupTime($0)) } ?? tr("まだバックアップされていません"),
                                action: nil,
                            ) {
                                Button(tr("今すぐ"), action: actions.onBackup).buttonStyle(TextActionStyle())
                                    .accessibilityLabel(tr("今すぐバックアップ"))
                            }
                            if state.rejectedRecords > 0 {
                                GroupDivider()
                                ActionRow(
                                    systemName: "exclamationmark.triangle",
                                    title: tr("バックアップできない記録 {0}件", state.rejectedRecords),
                                    tint: RemoStyle.amber,
                                    subtitle: tr("サーバーが受け付けなかった記録です。記録を編集すると再びバックアップを試みます"),
                                    action: nil,
                                )
                            }
                            GroupDivider()
                            let toggleVideoClip = { if state.videoClipEnabled { actions.onVideoClip(false) } else { confirmingVideoClip = true } }
                            ActionRow(systemName: "video", title: tr("動画も低解像度でバックアップ"), subtitle: tr("Wi-Fi接続時に、先頭60秒までを音声つきでクラウドへ保存します"), action: toggleVideoClip) {
                                Toggle("", isOn: Binding(get: { state.videoClipEnabled }, set: { _ in toggleVideoClip() }))
                                    .labelsHidden()
                                    .tint(RemoStyle.green)
                                    .allowsHitTesting(false)
                                    .accessibilityHidden(true)
                            }
                            .accessibilityValue(state.videoClipEnabled ? tr("オン") : tr("オフ"))
                            .accessibilityAddTraits(.isToggle)
                            GroupDivider()
                            ActionRow(systemName: "key", title: tr("AIツールとの接続（MCP）"), subtitle: tr("バックアップした滞在・移動・写真をAIツールから読み取り、編集できるようにします"), action: actions.onApiTokens) { RowChevron() }
                        }

                        SettingsGroup(tr("アカウント")) {
                            ActionRow(systemName: "person", title: email, subtitle: tr("ログイン中"), action: nil)
                            GroupDivider()
                            ActionRow(systemName: "envelope", title: tr("メールアドレスを変更"), action: actions.onChangeEmail) { RowChevron() }
                            GroupDivider()
                            ActionRow(systemName: "lock", title: tr("パスワードを変更"), action: actions.onChangePassword) { RowChevron() }
                            GroupDivider()
                            ActionRow(systemName: "rectangle.portrait.and.arrow.right", title: tr("ログアウト"), action: actions.onSignOut)
                            GroupDivider()
                            ActionRow(systemName: "person.badge.minus", title: tr("アカウントを削除"), tint: RemoStyle.danger, action: actions.onDeleteAccount)
                        }
                    } else {
                        BackupSignInCard(onOpenAuth: actions.onOpenAuth)
                    }

                    SettingsGroup(tr("表示")) {
                        ChoiceRow(systemName: "circle.lefthalf.filled", title: tr("テーマ"), options: AppTheme.allCases, selection: preferences.theme, label: \.label) {
                            actions.onDisplaySettings(DisplaySettings(theme: $0))
                        }
                        GroupDivider()
                        ChoiceRow(systemName: "globe", title: tr("言語"), options: AppLanguage.allCases, selection: preferences.language, label: \.label) {
                            actions.onDisplaySettings(DisplaySettings(language: $0))
                        }
                    }

                    SettingsGroup(tr("データ")) {
                        ActionRow(systemName: "square.and.arrow.up", title: tr("JSONをエクスポート"), subtitle: tr("期間を指定して位置と写真の情報、許可している場合は睡眠を書き出します"), action: actions.onExport) { RowChevron() }
                        GroupDivider()
                        ActionRow(systemName: "square.and.arrow.down", title: tr("JSONをインポート"), subtitle: tr("書き出したファイルから記録を読み込みます"), action: actions.onImport) { RowChevron() }
                    }

                    SettingsGroup(tr("法的情報")) {
                        ActionRow(systemName: "square.on.circle", title: tr("同梱アセット"), action: { showingLicenses = true }) { RowChevron() }
                    }

                    SettingsGroup(tr("削除")) {
                        ActionRow(systemName: "trash", title: tr("すべての記録を削除"), tint: RemoStyle.danger, action: actions.onDeleteAll)
                    }

                    Text(tr("Remo {0}\n記録は端末に保存されます。ログイン中は、記録と、写真・動画の縮小画像をバックアップします", version))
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
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isModal)
        .accessibilityAction(.escape, actions.onBack)
        .onEscapeKey(actions.onBack)
        .onAppear { AccessibilityNotification.ScreenChanged().post() }
        .onEscapeKey(when: confirmingVideoClip) { confirmingVideoClip = false }
        .sheet(isPresented: $showingLicenses) { LicensesSheet() }
        .alert(tr("動画をバックアップしますか？"), isPresented: $confirmingVideoClip) {
            Button(tr("オンにする")) { actions.onVideoClip(true) }
            Button(tr("キャンセル"), role: .cancel) {}
        } message: {
            Text(tr("動画の先頭60秒までを、低解像度で音声も含めてクラウドへ保存します。周りの会話なども残ります。Wi-Fi接続時だけ送信し、元の動画は送信しません。オフにしても保存済みの動画は残り、タイムラインの記録を削除すると消えます。"))
        }
    }

    private var locationAccessSubtitle: String {
        switch state.locationAccess {
        case .always: tr("常に許可されています。アプリを閉じている間も記録できます")
        case .whileInUse: tr("「常に許可」になっていません。アプリが終了された後や端末の再起動後は、Remoを開くまで記録が止まります")
        case .approximate: tr("「正確な位置情報」がオフです。滞在や移動を正しく記録するにはオンにしてください")
        case .none: tr("位置情報が許可されていません。記録するには許可が必要です")
        }
    }

    private var locationAccessLabel: String {
        switch state.locationAccess {
        case .always: tr("許可済み")
        case .whileInUse: tr("常に許可する")
        case .approximate: tr("正確にする")
        case .none: tr("許可する")
        }
    }

    private var sleepSubtitle: String {
        switch state.sleepAccess {
        case .granted: tr("ヘルスケアの睡眠をタイムラインに表示し、ログイン中はバックアップしています")
        case .noData: tr("睡眠を読み取れません。ヘルスケアに睡眠の記録がないか、Remoへの共有がオフになっています")
        case .notRequested, .unavailable: tr("ヘルスケアの睡眠をタイムラインに表示します。許可するとログイン中はバックアップも行います")
        }
    }

    private var sleepLabel: String {
        switch state.sleepAccess {
        case .granted: tr("許可済み")
        case .noData: tr("確認する")
        case .notRequested, .unavailable: tr("許可する")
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

/// A row that chooses one of a few values from a menu.
private struct ChoiceRow<Value: Hashable>: View {
    let systemName: String
    let title: String
    let options: [Value]
    let selection: Value
    let label: (Value) -> String
    let onSelect: (Value) -> Void

    var body: some View {
        ActionRow(systemName: systemName, title: title, action: nil) {
            Picker(title, selection: Binding(get: { selection }, set: { if $0 != selection { onSelect($0) } })) {
                ForEach(options, id: \.self) { Text(label($0)).tag($0) }
            }
            .pickerStyle(.menu)
            .labelsHidden()
            .tint(RemoStyle.inkSecondary)
            .frame(minHeight: 44)
        }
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
            SectionLabel(tr("バックアップ")).padding(.leading, 4)
            VStack(alignment: .leading, spacing: 16) {
                HStack(alignment: .top, spacing: 16) {
                    Image(systemName: "icloud.and.arrow.up").font(.system(size: 20)).foregroundStyle(RemoStyle.green).frame(width: 24, height: 24).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(tr("クラウドにバックアップ")).font(RemoFont.titleSmall).foregroundStyle(RemoStyle.ink)
                        Text(tr("ログインすると記録と、写真・動画の縮小画像をバックアップします。元の写真と動画は送信しません。")).font(RemoFont.bodySmall).foregroundStyle(RemoStyle.inkSecondary).fixedSize(horizontal: false, vertical: true)
                    }
                    .accessibilityElement(children: .combine)
                }
                Button(tr("ログイン・新規登録"), action: onOpenAuth).buttonStyle(PrimaryButtonStyle())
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
            Text(tr("JSONをエクスポート")).font(RemoFont.dialogTitle).foregroundStyle(RemoStyle.ink).padding(.bottom, 16)
                .accessibilityAddTraits(.isHeader)
            VStack(spacing: 8) {
                DateField(label: tr("開始日"), value: startDate) { editing = .start }
                DateField(label: tr("終了日"), value: endDate) { editing = .end }
            }
            Text(invalid ? tr("終了日は開始日以降にしてください") : tr("位置 {0}件 · 写真と動画 {1}件", counts.locations, counts.photos))
                .font(RemoFont.bodySmall)
                .foregroundStyle(invalid ? RemoStyle.danger : RemoStyle.inkSecondary)
                .padding(.top, 12)
                .padding(.leading, 4)
            HStack(spacing: 8) {
                Spacer()
                Button(tr("キャンセル")) { dismiss() }.buttonStyle(TextActionStyle())
                Button(tr("書き出す")) { dismiss(); onExport() }.buttonStyle(TextActionStyle()).disabled(invalid)
                    .keyboardShortcut(editing == nil ? .defaultAction : nil)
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
        .onEscapeKey { dismiss() }
        .onChange(of: invalid) { _, invalid in if invalid { announce(tr("終了日は開始日以降にしてください")) } }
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
                Image(systemName: "calendar").font(.system(size: 17)).foregroundStyle(RemoStyle.inkSecondary).accessibilityHidden(true)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .background(RemoStyle.surfaceMuted, in: RoundedRectangle(cornerRadius: RemoRadius.medium, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityHint(tr("{0}を変更", label))
    }
}
