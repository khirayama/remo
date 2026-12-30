import { useEffect, useState } from "react";
import { apiOrigin } from "./api-base";
import { ApiToken, ApiTokenScope, createApiToken, deleteApiToken, listApiTokens, UnauthorizedError } from "./life-api";
import { buildMcpClientExamples } from "./mcp-clients";
import { announce, Dialog, formatDate, Icon, IconButton, Spinner, Switch, TextField } from "./ui";
import { t } from "./i18n";

/** The MCP endpoint, on the same origin as the API the app uses. */
export const MCP_ENDPOINT_URL = `${apiOrigin}/api/mcp`;
const MAX_NAME_LENGTH = 50;

function CopyButton({ text, label }: { text: string; label: string }) {
  const [copied, setCopied] = useState(false);
  return <button type="button" className="text-button copy-button" onClick={() => {
    // The clipboard API is missing in insecure contexts; the token stays selectable.
    if (!navigator.clipboard) return;
    void navigator.clipboard.writeText(text).then(() => { setCopied(true); announce(t("コピーしました")); setTimeout(() => setCopied(false), 1500); }, () => {});
  }} aria-label={t("{0}をコピー", label)}><Icon name="contentCopy" size={18}/>{copied ? t("コピーしました") : t("コピー")}</button>;
}

/**
 * Issues and revokes tokens for AI tools (MCP). A new token is shown once,
 * with setup snippets for common tools; it cannot be shown again.
 */
export function ApiTokenDialog({ onDismiss, onUnauthorized }: { onDismiss: () => void; onUnauthorized: () => void }) {
  const [tokens, setTokens] = useState<ApiToken[]>();
  const [name, setName] = useState("");
  const [scope, setScope] = useState<ApiTokenScope>("read");
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string>();
  const [created, setCreated] = useState<ApiToken & { token: string }>();

  const fail = (caught: unknown, message: string) => {
    if (caught instanceof UnauthorizedError) { onUnauthorized(); return; }
    setError(message);
  };

  useEffect(() => {
    listApiTokens().then(setTokens, (caught: unknown) => fail(caught, t("トークンを読み込めませんでした。通信環境を確認してください")));
  }, []);

  async function issue() {
    setBusy(true);
    setError(undefined);
    try {
      const result = await createApiToken(name.trim(), scope);
      if ("created" in result) {
        setCreated(result.created);
        setTokens((current) => [result.created, ...(current ?? [])].map(({ id, name, scope, createdAt, expiresAt }) => ({ id, name, scope, createdAt, expiresAt })));
        setName("");
        setScope("read");
      } else {
        setError(result.error === "token_limit" ? t("発行できるトークンの上限に達しています。不要なトークンを削除してください") : t("トークンを発行できませんでした。通信環境を確認してください"));
      }
    } catch (caught) {
      fail(caught, t("トークンを発行できませんでした。通信環境を確認してください"));
    }
    setBusy(false);
  }

  async function revoke(token: ApiToken) {
    setBusy(true);
    setError(undefined);
    try {
      await deleteApiToken(token.id);
      setTokens((current) => current?.filter((item) => item.id !== token.id));
      if (created?.id === token.id) setCreated(undefined);
    } catch (caught) {
      fail(caught, t("トークンを削除できませんでした。通信環境を確認してください"));
    }
    setBusy(false);
  }

  if (created) {
    // The token is shown only once: a tap outside or Escape must not lose it,
    // so only the button closes this.
    return <Dialog key="created" icon="key" title={t("トークンを発行しました")} dismissable={false} onDismiss={() => setCreated(undefined)} actions={
      <button type="button" className="text-button" onClick={() => setCreated(undefined)}>{t("完了")}</button>
    }>
      <p>{t("このトークンは今だけ表示されます。閉じると再表示できないため、AIツールに設定してから閉じてください。")}</p>
      <div className="token-value"><code>{created.token}</code><CopyButton text={created.token} label={t("トークン")}/></div>
      <div className="token-value"><code>{MCP_ENDPOINT_URL}</code><CopyButton text={MCP_ENDPOINT_URL} label={t("接続先URL")}/></div>
      <div className="mcp-examples">
        <strong className="dialog-strong">{t("AIツールの設定例")}</strong>
        {buildMcpClientExamples(MCP_ENDPOINT_URL, created.token).map((example) => <details key={example.name}>
          <summary>{example.name}<small>{example.location}</small></summary>
          <pre tabIndex={0} aria-label={t("{0}の設定", example.name)}>{example.snippet}</pre>
          <CopyButton text={example.snippet} label={t("{0}の設定", example.name)}/>
        </details>)}
      </div>
    </Dialog>;
  }

  return <Dialog icon="key" title={t("AIツールとの接続（MCP）")} onDismiss={() => { if (!busy) onDismiss(); }} actions={
    <button type="button" className="text-button" disabled={busy} onClick={onDismiss}>{t("閉じる")}</button>
  }>
    <p>{t("Claude などのAIツールから、クラウドにバックアップした滞在・移動・場所名・写真（縮小版）を読み取れるようにします。トークンを知っている人は記録と写真を見られるため、他人に共有しないでください。不要になったら削除してください。")}</p>
    <form className="token-form" onSubmit={(event) => { event.preventDefault(); if (!busy) void issue(); }}>
      <TextField label={t("名前（任意）")} value={name} maxLength={MAX_NAME_LENGTH} disabled={busy} onChange={(event) => setName(event.target.value)}/>
      <button type="submit" className="filled-button" disabled={busy || tokens === undefined}>{t("発行")}</button>
    </form>
    <div className="token-scope">
      <span><strong>{t("記録の編集を許可")}</strong><small>{t("AIツールが場所名の登録・統合、滞在の補正（測位の除外・滞在をつなげる・滞在ではない）、写真の位置の変更、写真・位置の記録の削除を行えます。補正と写真の位置は元に戻せますが、削除した記録は戻せません。")}</small></span>
      <Switch checked={scope === "write"} label={t("記録の編集を許可")} onChange={() => { if (!busy) setScope((current) => current === "write" ? "read" : "write"); }}/>
    </div>
    {error && <p className="field-error" role="alert">{error}</p>}
    {tokens === undefined
      ? !error && <div className="token-loading"><Spinner size={20}/></div>
      : tokens.length === 0
        ? <p>{t("発行済みのトークンはありません。")}</p>
        : <ul className="token-list">{tokens.map((token) => <li key={token.id}>
          <span><strong>{token.name || t("名前なし")}{token.scope === "write" && <span className="token-badge">{t("編集可")}</span>}</strong><small>{t("{0}に発行{1}", formatDate(new Date(token.createdAt)), token.expiresAt ? t(" · {0}まで有効", formatDate(new Date(token.expiresAt))) : "")}</small></span>
          <IconButton icon="deleteOutline" label={t("{0}のトークンを削除", token.name || t("名前なし"))} disabled={busy} onClick={() => void revoke(token)}/>
        </li>)}</ul>}
  </Dialog>;
}
