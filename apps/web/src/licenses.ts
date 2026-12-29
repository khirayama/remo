/** One notice in Settings, under 「法的情報」. */
export interface License {
  name: string;
  /** The version and the license, as far as they are known. */
  detail: string;
  source?: string;
  text: string;
}

/** The npm packages in the build, which Vite lists (`build.license`). The dev server has no such file. */
export async function openSourceLicenses(): Promise<License[]> {
  const response = await fetch("/licenses.json");
  if (!response.ok) throw new Error(`licenses.json: ${response.status}`);
  const packages = (await response.json()) as { name: string; version: string; identifier?: string; text?: string }[];
  return packages.map(({ name, version, identifier, text }) => ({
    name,
    detail: [version, identifier].filter(Boolean).join(" / "),
    text: text ?? "",
  }));
}

/** Fonts and icons that are copied into the app (`shared/licenses/manual-licenses.json`). */
export async function bundledAssetLicenses(): Promise<License[]> {
  const { default: assets } = await import("../../../shared/licenses/manual-licenses.json");
  return assets
    .map(({ name, license, source, text }) => ({ name, detail: license, source, text }));
}
