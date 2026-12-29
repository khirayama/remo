import SwiftUI

/// Sign-in / sign-up screen on the night background, matching Android's `AuthScreen`.
struct AuthView: View {
    @EnvironmentObject private var auth: AuthStore
    let onClose: () -> Void
    @State private var email = ""
    @State private var password = ""
    @State private var signUp = false
    @State private var showPassword = false
    @FocusState private var focusedField: Field?

    private enum Field { case email, password }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    IconButton(systemName: "xmark", label: tr("閉じる"), tint: RemoStyle.onNight, action: onClose).offset(x: -12)
                    Spacer()
                }
                .frame(minHeight: 56)

                HStack(spacing: 8) {
                    Image(decorative: "AppMark")
                        .resizable()
                        .scaledToFill()
                        .scaleEffect(1.3)
                        .frame(width: 40, height: 40)
                        .clipShape(RoundedRectangle(cornerRadius: RemoRadius.medium, style: .continuous))
                    Text("remo").font(RemoFont.headline).foregroundStyle(RemoStyle.onNight)
                }
                .padding(.top, 8)

                Text(tr("毎日を、静かに。\n自分のために。"))
                    .font(RemoFont.display)
                    .foregroundStyle(RemoStyle.onNight)
                    .lineSpacing(4)
                    .padding(.top, 24)
                    .accessibilityAddTraits(.isHeader)
                Text(tr("位置と写真を1日の地図にまとめて、あとから眺められます。ログインすると記録がバックアップされ、Webや他の端末でも見られます。"))
                    .font(RemoFont.bodyMedium)
                    .foregroundStyle(RemoStyle.onNightMuted)
                    .lineSpacing(4)
                    .padding(.top, 12)

                VStack(alignment: .leading, spacing: 16) {
                    ModeSegments(signUp: $signUp) { auth.errorMessage = nil }
                    VStack(alignment: .leading, spacing: 4) {
                        Text(signUp ? tr("はじめましょう") : tr("おかえりなさい")).font(RemoFont.headline).foregroundStyle(RemoStyle.ink)
                            .accessibilityAddTraits(.isHeader)
                        Text(signUp ? tr("メールアドレスとパスワードで登録します。") : tr("登録したメールアドレスでログインします。"))
                            .font(RemoFont.bodyMedium).foregroundStyle(RemoStyle.inkSecondary)
                    }
                    AuthField(icon: "envelope", focused: focusedField == .email) {
                        TextField(tr("メールアドレス"), text: $email, prompt: Text(tr("メールアドレス")).foregroundStyle(RemoStyle.inkSecondary))
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.emailAddress)
                            .textContentType(.username)
                            .focused($focusedField, equals: .email)
                            .submitLabel(.next)
                            .onSubmit { focusedField = .password }
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        AuthField(icon: "lock", focused: focusedField == .password) {
                            Group {
                                if showPassword { TextField(tr("パスワード"), text: $password, prompt: Text(tr("パスワード")).foregroundStyle(RemoStyle.inkSecondary)) }
                                else { SecureField(tr("パスワード"), text: $password, prompt: Text(tr("パスワード")).foregroundStyle(RemoStyle.inkSecondary)) }
                            }
                            .textContentType(signUp ? .newPassword : .password)
                            .focused($focusedField, equals: .password)
                            .submitLabel(.done)
                            .onSubmit(submit)
                            Button { showPassword.toggle() } label: {
                                Image(systemName: showPassword ? "eye.slash" : "eye").font(.system(size: 17)).foregroundStyle(RemoStyle.inkSecondary).frame(width: 44, height: 44)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(showPassword ? tr("パスワードを隠す") : tr("パスワードを表示"))
                        }
                        if signUp {
                            Text(tr("8文字以上")).font(RemoFont.bodySmall).foregroundStyle(RemoStyle.inkSecondary).padding(.leading, 16)
                        }
                    }
                    if let error = auth.errorMessage {
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: "exclamationmark.circle").font(.system(size: 16)).foregroundStyle(RemoStyle.danger).frame(width: 20, height: 20).accessibilityHidden(true)
                            Text(error).font(RemoFont.bodySmall).foregroundStyle(RemoStyle.danger).padding(.top, 2)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                        .background(RemoStyle.dangerContainer, in: RoundedRectangle(cornerRadius: RemoRadius.medium, style: .continuous))
                    }
                    Button(action: submit) {
                        if auth.isSubmitting { ProgressView().tint(RemoStyle.onGreen) } else { Text(signUp ? tr("アカウントを作成") : tr("ログイン")) }
                    }
                    // The spinner has no name of its own.
                    .accessibilityLabel(signUp ? tr("アカウントを作成") : tr("ログイン"))
                    .buttonStyle(PrimaryButtonStyle())
                    .disabled(auth.isSubmitting)
                }
                .padding(20)
                .background(RemoStyle.surface, in: RoundedRectangle(cornerRadius: RemoRadius.extraLarge, style: .continuous))
                .padding(.top, 24)

                Button(tr("ログインせずに使う"), action: onClose)
                    .buttonStyle(TextActionStyle(color: RemoStyle.onNightMuted))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 16)
            }
            .frame(maxWidth: 520)
            .padding(.horizontal, 20)
            .frame(maxWidth: .infinity)
        }
        .scrollDismissesKeyboard(.interactively)
        .background(RemoStyle.night.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .accessibilityAction(.escape, onClose)
        .onEscapeKey(onClose)
        .onChange(of: auth.errorMessage) { _, message in
            guard let message else { return }
            announce(message)
            // Back to the first field to fill in; with both filled, to the address.
            focusedField = !email.isEmpty && password.isEmpty ? .password : .email
        }
    }

    private func submit() {
        focusedField = nil
        Task { await auth.authenticate(email: email, password: password, signUp: signUp) }
    }
}

private struct ModeSegments: View {
    @Binding var signUp: Bool
    let onChange: () -> Void

    var body: some View {
        HStack(spacing: 0) {
            segment(tr("ログイン"), value: false)
            Rectangle().fill(RemoStyle.outlineStrong).frame(width: 1)
            segment(tr("新規登録"), value: true)
        }
        .frame(minHeight: 44)
        .clipShape(Capsule())
        .overlay(Capsule().stroke(RemoStyle.inkTertiary, lineWidth: 1))
    }

    private func segment(_ title: String, value: Bool) -> some View {
        Button {
            guard signUp != value else { return }
            signUp = value
            onChange()
        } label: {
            Text(title)
                .font(RemoFont.labelLarge)
                .foregroundStyle(signUp == value ? RemoStyle.onGreenContainer : RemoStyle.inkSecondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(signUp == value ? RemoStyle.greenContainer : RemoStyle.surface)
                .selectionOutline(signUp == value, in: Rectangle())
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(signUp == value ? .isSelected : [])
    }
}

/// 56pt outlined field with a leading icon; the outline turns green while focused.
private struct AuthField<Content: View>: View {
    let icon: String
    let focused: Bool
    @ViewBuilder let content: Content

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: icon).font(.system(size: 18)).foregroundStyle(focused ? RemoStyle.green : RemoStyle.inkSecondary).frame(width: 24).accessibilityHidden(true)
            content
        }
        .font(RemoFont.bodyLarge)
        .foregroundStyle(RemoStyle.ink)
        .tint(RemoStyle.green)
        .padding(.leading, 12)
        .padding(.trailing, 4)
        .frame(minHeight: 56)
        .background(RemoStyle.surface, in: RoundedRectangle(cornerRadius: RemoRadius.medium, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: RemoRadius.medium, style: .continuous).stroke(focused ? RemoStyle.green : RemoStyle.inkTertiary, lineWidth: focused ? 2 : 1))
    }
}
