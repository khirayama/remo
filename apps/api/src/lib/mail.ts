import type { Env } from "../env";
import type { Language } from "./user-settings";

type Mail = [subject: string, text: string];

// Sends through Resend. Local development logs the message instead; in
// production a missing mail configuration is an error, so a reset or
// verification link is never silently dropped.
export async function sendMail(env: Env, to: string, [subject, text]: Mail): Promise<void> {
  if (env.RESEND_API_KEY && env.MAIL_FROM) {
    const response = await fetch("https://api.resend.com/emails", {
      method: "POST",
      headers: {
        Authorization: `Bearer ${env.RESEND_API_KEY}`,
        "Content-Type": "application/json",
      },
      body: JSON.stringify({ from: env.MAIL_FROM, to, subject, text }),
    });
    if (!response.ok) throw new Error(`Mail delivery failed: ${response.status}`);
    return;
  }
  if (env.APP_ENV === "production") throw new Error("Mail delivery is not configured");
  console.info(`[remo] mail to ${to}: ${subject}\n${text}`);
}

export function passwordResetMail(language: Language, url: string): Mail {
  return language === "en"
    ? ["Reset your Remo password", `To reset your Remo password, open this link within 1 hour.

${url}

If you did not ask for this, ignore this mail. Your password stays the same.
`]
    : ["Remo パスワードの再設定", `Remo のパスワードを再設定するには、1 時間以内に次のリンクを開いてください。

${url}

心当たりがない場合は、このメールを無視してください。パスワードは変わりません。
`];
}

/** For a new account and for a new address of an existing one. */
export function confirmAddressMail(language: Language, url: string): Mail {
  return language === "en"
    ? ["Confirm your email address for Remo", `To use this address for your Remo account, open this link within 1 hour.

${url}

If you did not ask for this, ignore this mail.
`]
    : ["Remo メールアドレスの確認", `このメールアドレスを Remo のアカウントで使うには、1 時間以内に次のリンクを開いてください。

${url}

心当たりがない場合は、このメールを無視してください。
`];
}

/** Sent to the current address, so a hijacked account cannot be moved unseen. */
export function emailChangeNotice(language: Language): Mail {
  return language === "en"
    ? ["Your Remo email address is being changed", `Someone asked to change the email address of your Remo account. The change is complete once the link sent to the new address is opened.

If this was not you, change your password right away in the settings of Remo. Every other device will be signed out.
`]
    : ["Remo メールアドレスの変更を受け付けました", `Remo のアカウントで、メールアドレスを変更する操作がありました。新しいアドレスに届いた確認メールのリンクを開くと、変更が完了します。

心当たりがない場合は、Remo の設定からすぐにパスワードを変更してください。ほかの端末からはログアウトされます。
`];
}
