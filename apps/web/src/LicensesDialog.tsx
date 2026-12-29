import { useEffect, useState } from "react";
import { t } from "./i18n";
import { bundledAssetLicenses, openSourceLicenses, type License } from "./licenses";
import { Dialog, Spinner } from "./ui";

export type LicenseKind = "openSource" | "bundledAssets";

/** The licenses of what the app ships. Matches LicensesDialog on Android and LicensesSheet on iOS. */
export function LicensesDialog({ kind, onDismiss }: { kind: LicenseKind; onDismiss: () => void }) {
  const [licenses, setLicenses] = useState<License[]>();
  const [failed, setFailed] = useState(false);
  useEffect(() => {
    (kind === "openSource" ? openSourceLicenses : bundledAssetLicenses)().then(setLicenses, () => setFailed(true));
  }, [kind]);
  return <Dialog title={kind === "openSource" ? t("オープンソースライセンス") : t("同梱アセット")} onDismiss={onDismiss} actions={
    <button type="button" className="text-button" onClick={onDismiss}>{t("閉じる")}</button>
  }>
    {failed ? <p className="field-error" role="alert">{t("ライセンス情報を読み込めませんでした")}</p> : licenses ? licenses.map((license) => <details key={`${license.name} ${license.detail}`} className="license">
      <summary>{license.name} <small>{license.detail}</small></summary>
      {license.source && <a href={license.source} target="_blank" rel="noreferrer">{license.source}</a>}
      {license.text ? <pre>{license.text}</pre> : null}
    </details>) : <Spinner/>}
  </Dialog>;
}
