import { FormEvent, ReactNode, useId, useState } from "react";
import { t } from "./i18n";
import { AccountChangeError, changeEmail, changePassword } from "./life-api";
import { IconName } from "./icons";
import { Dialog, TextField } from "./ui";

const MIN_PASSWORD_LENGTH = 8;

function errorMessage(error: AccountChangeError): string {
  switch (error) {
    case "invalid_password": return t("パスワードが正しくありません");
    case "same_email": return t("現在と同じメールアドレスです");
    case "invalid_email": return t("メールアドレスの形式を確認してください");
    case "password_too_short": return t("パスワードは8文字以上で入力してください");
    case "rate_limited": return t("試行回数が多すぎます。しばらくしてから再度お試しください");
    default: return t("変更できませんでした。通信環境を確認してください");
  }
}

const CloseButton = ({ onClick }: { onClick: () => void }) =>
  <button type="button" className="text-button" onClick={onClick}>{t("閉じる")}</button>;

/** A form in a dialog that stays open while the change is being saved. */
function ChangeDialog({ icon, title, submitLabel, canSubmit, onSubmit, onDismiss, children }: { icon: IconName; title: string; submitLabel: string; canSubmit: boolean; onSubmit: () => Promise<void>; onDismiss: () => void; children: (saving: boolean) => ReactNode }) {
  const formId = useId();
  const [saving, setSaving] = useState(false);
  async function submit(event: FormEvent) {
    event.preventDefault();
    if (saving || !canSubmit) return;
    setSaving(true);
    try { await onSubmit(); } finally { setSaving(false); }
  }
  return <Dialog icon={icon} title={title} onDismiss={() => { if (!saving) onDismiss(); }} actions={<>
    <button type="button" className="text-button" disabled={saving} onClick={onDismiss}>{t("キャンセル")}</button>
    <button type="submit" form={formId} className="text-button" disabled={saving || !canSubmit}>{saving ? t("送信中…") : submitLabel}</button>
  </>}><form id={formId} className="dialog-fields" noValidate onSubmit={(event) => void submit(event)}>{children(saving)}</form></Dialog>;
}

export function EmailChangeDialog({ email, onDismiss, onUnauthorized }: { email: string; onDismiss: () => void; onUnauthorized: () => void }) {
  const [newEmail, setNewEmail] = useState("");
  const [password, setPassword] = useState("");
  const [error, setError] = useState<AccountChangeError>();
  const [sent, setSent] = useState(false);
  const address = newEmail.trim();
  if (sent) {
    return <Dialog icon="email" title={t("確認メールを送信しました")} onDismiss={onDismiss} actions={<CloseButton onClick={onDismiss}/>}>
      <p>{t("{0} に届いたメールのリンクを開くと、変更が完了します。", address)}</p>
    </Dialog>;
  }
  const aboutEmail = error === "same_email" || error === "invalid_email";
  return <ChangeDialog icon="email" title={t("メールアドレスを変更")} submitLabel={t("確認メールを送信")} canSubmit={address !== "" && password !== ""} onDismiss={onDismiss} onSubmit={async () => {
    const failure = await changeEmail(address, password);
    if (failure === "unauthorized") onUnauthorized();
    else if (failure) setError(failure);
    else setSent(true);
  }}>{(saving) => <>
    <p>{t("現在のメールアドレス: {0}", email)}</p>
    <TextField label={t("新しいメールアドレス")} type="email" autoComplete="email" value={newEmail} disabled={saving} error={error && aboutEmail ? errorMessage(error) : undefined} onChange={(event) => { setNewEmail(event.target.value); setError(undefined); }}/>
    <TextField label={t("現在のパスワード")} type="password" autoComplete="current-password" value={password} disabled={saving} error={error && !aboutEmail ? errorMessage(error) : undefined} onChange={(event) => { setPassword(event.target.value); setError(undefined); }}/>
  </>}</ChangeDialog>;
}

export function PasswordChangeDialog({ email, onDismiss, onUnauthorized }: { email: string; onDismiss: () => void; onUnauthorized: () => void }) {
  const [currentPassword, setCurrentPassword] = useState("");
  const [newPassword, setNewPassword] = useState("");
  const [confirmation, setConfirmation] = useState("");
  const [error, setError] = useState<AccountChangeError>();
  const [changed, setChanged] = useState(false);
  if (changed) {
    return <Dialog icon="lock" title={t("パスワードを変更しました")} onDismiss={onDismiss} actions={<CloseButton onClick={onDismiss}/>}>
      <p>{t("ほかの端末からはログアウトされます。")}</p>
    </Dialog>;
  }
  const tooShort = newPassword !== "" && newPassword.length < MIN_PASSWORD_LENGTH;
  const mismatch = confirmation !== "" && confirmation !== newPassword;
  return <ChangeDialog icon="lock" title={t("パスワードを変更")} submitLabel={t("変更する")} canSubmit={currentPassword !== "" && newPassword.length >= MIN_PASSWORD_LENGTH && confirmation === newPassword} onDismiss={onDismiss} onSubmit={async () => {
    const failure = await changePassword(currentPassword, newPassword);
    if (failure === "unauthorized") onUnauthorized();
    else if (failure) setError(failure);
    else setChanged(true);
  }}>{(saving) => <>
    <p>{t("変更すると、ほかの端末からはログアウトされます。")}</p>
    {/* Tells password managers whose password this is. */}
    <input type="email" autoComplete="username" value={email} readOnly hidden/>
    <TextField label={t("現在のパスワード")} type="password" autoComplete="current-password" value={currentPassword} disabled={saving} error={error && errorMessage(error)} onChange={(event) => { setCurrentPassword(event.target.value); setError(undefined); }}/>
    <TextField label={t("新しいパスワード")} type="password" autoComplete="new-password" value={newPassword} disabled={saving} supporting={t("8文字以上")} error={tooShort ? t("パスワードは8文字以上で入力してください") : undefined} onChange={(event) => setNewPassword(event.target.value)}/>
    <TextField label={t("新しいパスワード（確認）")} type="password" autoComplete="new-password" value={confirmation} disabled={saving} error={mismatch ? t("確認用のパスワードが一致しません") : undefined} onChange={(event) => setConfirmation(event.target.value)}/>
  </>}</ChangeDialog>;
}

/** Shown when the link in the confirmation mail was opened. */
export function EmailChangedDialog({ result, onDismiss }: { result: "done" | "failed"; onDismiss: () => void }) {
  return result === "done"
    ? <Dialog icon="email" title={t("メールアドレスを変更しました")} onDismiss={onDismiss} actions={<CloseButton onClick={onDismiss}/>}>
      <p>{t("次回から新しいメールアドレスでログインしてください。")}</p>
    </Dialog>
    : <Dialog icon="errorOutline" iconTone="danger" title={t("メールアドレスを変更できませんでした")} onDismiss={onDismiss} actions={<CloseButton onClick={onDismiss}/>}>
      <p>{t("リンクの期限が切れているか、すでに使われています。設定からもう一度変更してください。")}</p>
    </Dialog>;
}
