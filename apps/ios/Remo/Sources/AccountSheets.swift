import SwiftUI

private let minPasswordLength = 8

/// Changes that need the current password. The server mails a link to the new
/// address, or signs out every other device. Matches the web app's
/// AccountDialogs and Android's AccountDialogs.
@MainActor
extension AuthStore {
    /// Returns an error message, or nil once the confirmation mail is on its way.
    func changeEmail(to newEmail: String, password: String) async -> String? {
        await changeAccount("api/v1/account/email", ["newEmail": newEmail, "password": password])
    }

    /// Returns an error message, or nil once the password has changed.
    func changePassword(from currentPassword: String, to newPassword: String) async -> String? {
        await changeAccount("api/v1/account/password", ["currentPassword": currentPassword, "newPassword": newPassword])
    }

    private func changeAccount(_ path: String, _ body: [String: String]) async -> String? {
        struct Failure: Decodable {
            struct Detail: Decodable { let code: String }
            let error: Detail
        }
        do {
            let (data, http) = try await sessionRequest(path, method: "POST", json: body)
            if (200..<300).contains(http.statusCode) { return nil }
            if http.statusCode == 429 { return tr("試行回数が多すぎます。しばらくしてから再度お試しください") }
            switch (try? JSONDecoder().decode(Failure.self, from: data))?.error.code {
            case "invalid_password": return tr("パスワードが正しくありません")
            case "same_email": return tr("現在と同じメールアドレスです")
            case "invalid_email": return tr("メールアドレスの形式を確認してください")
            case "password_too_short": return tr("パスワードは8文字以上で入力してください")
            default: return tr("変更できませんでした。通信環境を確認してください")
            }
        } catch APIRequestError.unauthorized {
            expireSession()
            return tr("ログインの有効期限が切れました。設定からもう一度ログインしてください")
        } catch {
            return tr("変更できませんでした。通信環境を確認してください")
        }
    }
}

struct EmailChangeSheet: View {
    @EnvironmentObject private var auth: AuthStore
    @State private var newEmail = ""
    @State private var password = ""
    @State private var saving = false
    @State private var error: String?
    @State private var sent = false
    @FocusState private var focusedField: Field?

    private enum Field { case email, password }

    private var address: String { newEmail.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        AccountSheet(
            systemName: "envelope",
            title: sent ? tr("確認メールを送信しました") : tr("メールアドレスを変更"),
            submitLabel: tr("確認メールを送信"),
            canSubmit: !address.isEmpty && !password.isEmpty,
            saving: saving,
            done: sent,
            onSubmit: submit
        ) {
            if sent {
                SheetText(tr("{0} に届いたメールのリンクを開くと、変更が完了します。", address))
            } else {
                SheetText(tr("現在のメールアドレス: {0}", auth.user?.email ?? ""))
                TextField(tr("新しいメールアドレス"), text: $newEmail)
                    .textContentType(.emailAddress)
                    .keyboardType(.emailAddress)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .focused($focusedField, equals: .email)
                    .submitLabel(.next)
                    .onSubmit { focusedField = .password }
                    .modifier(SheetFieldStyle())
                    .onAppear { focusedField = .email }
                SecureField(tr("現在のパスワード"), text: $password)
                    .textContentType(.password)
                    .focused($focusedField, equals: .password)
                    .submitLabel(.send)
                    .onSubmit {
                        if address.isEmpty { focusedField = .email }
                        else if !password.isEmpty, !saving { submit() }
                    }
                    .modifier(SheetFieldStyle())
                if let error { SheetError(error) }
            }
        }
    }

    private func submit() {
        saving = true
        error = nil
        Task {
            error = await auth.changeEmail(to: address, password: password)
            sent = error == nil
            saving = false
            announce(error ?? tr("確認メールを送信しました"))
            if let error { focusedField = error == tr("パスワードが正しくありません") ? .password : .email }
        }
    }
}

struct PasswordChangeSheet: View {
    @EnvironmentObject private var auth: AuthStore
    @State private var currentPassword = ""
    @State private var newPassword = ""
    @State private var confirmation = ""
    @State private var saving = false
    @State private var error: String?
    @State private var changed = false
    @FocusState private var focusedField: Field?

    private enum Field { case current, new, confirmation }

    private var canSubmit: Bool { !currentPassword.isEmpty && newPassword.count >= minPasswordLength && confirmation == newPassword }

    /// What is wrong with the new password so far; nothing before it is typed.
    private var problem: String? {
        if !newPassword.isEmpty, newPassword.count < minPasswordLength { return tr("パスワードは8文字以上で入力してください") }
        if !confirmation.isEmpty, confirmation != newPassword { return tr("確認用のパスワードが一致しません") }
        return nil
    }

    var body: some View {
        AccountSheet(
            systemName: "lock",
            title: changed ? tr("パスワードを変更しました") : tr("パスワードを変更"),
            submitLabel: tr("変更する"),
            canSubmit: canSubmit,
            saving: saving,
            done: changed,
            onSubmit: submit
        ) {
            if changed {
                SheetText(tr("ほかの端末からはログアウトされます。"))
            } else {
                SheetText(tr("変更すると、ほかの端末からはログアウトされます。"))
                SecureField(tr("現在のパスワード"), text: $currentPassword)
                    .textContentType(.password)
                    .focused($focusedField, equals: .current)
                    .submitLabel(.next)
                    .onSubmit { focusedField = .new }
                    .modifier(SheetFieldStyle())
                    .onAppear { focusedField = .current }
                SecureField(tr("新しいパスワード"), text: $newPassword)
                    .textContentType(.newPassword)
                    .focused($focusedField, equals: .new)
                    .submitLabel(.next)
                    .onSubmit { focusedField = .confirmation }
                    .modifier(SheetFieldStyle())
                SecureField(tr("新しいパスワード（確認）"), text: $confirmation)
                    .textContentType(.newPassword)
                    .focused($focusedField, equals: .confirmation)
                    .submitLabel(.send)
                    .onSubmit(submitOrFix)
                    .modifier(SheetFieldStyle())
                if let message = error ?? problem { SheetError(message) }
            }
        }
    }

    /// Return in the last field submits, or goes to the first field to fix.
    private func submitOrFix() {
        guard !saving else { return }
        if canSubmit { return submit() }
        focusedField = currentPassword.isEmpty ? .current : newPassword.count < minPasswordLength ? .new : .confirmation
        if let problem { announce(problem) }
    }

    private func submit() {
        saving = true
        error = nil
        Task {
            error = await auth.changePassword(from: currentPassword, to: newPassword)
            changed = error == nil
            saving = false
            announce(error ?? tr("パスワードを変更しました"))
            if let error { focusedField = error == tr("パスワードが正しくありません") ? .current : .new }
        }
    }
}

/// A form that stays open while the change is being saved, then says what happened.
private struct AccountSheet<Content: View>: View {
    let systemName: String
    let title: String
    let submitLabel: String
    let canSubmit: Bool
    let saving: Bool
    let done: Bool
    let onSubmit: () -> Void
    @ViewBuilder let content: Content
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                VStack(spacing: 16) {
                    Image(systemName: systemName).font(.system(size: 22)).foregroundStyle(RemoStyle.inkSecondary).accessibilityHidden(true)
                    Text(title).font(RemoFont.dialogTitle).foregroundStyle(RemoStyle.ink).multilineTextAlignment(.center)
                        .accessibilityAddTraits(.isHeader)
                }
                .frame(maxWidth: .infinity)
                content.disabled(saving)
            }
            .padding(.horizontal, 24)
            .padding(.top, 28)
            .padding(.bottom, 16)
        }
        .safeAreaInset(edge: .bottom) {
            HStack(spacing: 8) {
                Spacer()
                if done {
                    Button(tr("閉じる")) { dismiss() }.buttonStyle(TextActionStyle())
                } else {
                    Button(tr("キャンセル")) { dismiss() }.buttonStyle(TextActionStyle()).disabled(saving)
                    Button(saving ? tr("送信中…") : submitLabel, action: onSubmit).buttonStyle(TextActionStyle()).disabled(saving || !canSubmit)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(RemoStyle.surface)
        }
        .background(RemoStyle.surface)
        .presentationDetents([.medium, .large])
        .presentationCornerRadius(RemoRadius.extraLarge)
        .presentationBackground(RemoStyle.surface)
        .interactiveDismissDisabled(saving)
        .onEscapeKey { if !saving { dismiss() } }
    }
}

private struct SheetText: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text).font(RemoFont.bodyMedium).foregroundStyle(RemoStyle.inkSecondary).fixedSize(horizontal: false, vertical: true)
    }
}

private struct SheetError: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text).font(RemoFont.bodySmall).foregroundStyle(RemoStyle.danger).fixedSize(horizontal: false, vertical: true)
    }
}

private struct SheetFieldStyle: ViewModifier {
    func body(content: Content) -> some View {
        content
            .font(RemoFont.bodyLarge)
            .foregroundStyle(RemoStyle.ink)
            .padding(.horizontal, 16)
            .frame(minHeight: 48)
            .background(RemoStyle.surfaceMuted, in: RoundedRectangle(cornerRadius: RemoRadius.medium, style: .continuous))
    }
}
