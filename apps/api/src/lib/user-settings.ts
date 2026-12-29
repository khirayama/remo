import { Hono } from "hono";
import type { Env } from "../env";
import type { AppContext } from "./auth";

const THEMES: readonly unknown[] = ["system", "light", "dark"];
const LANGUAGES: readonly unknown[] = ["ja", "en"];

export type Language = "ja" | "en";

/** Display settings shared between an account's devices. Null until chosen on one of them. */
export interface UserSettings {
  theme: "system" | "light" | "dark" | null;
  language: Language | null;
}

async function readUserSettings(db: D1Database, userId: string): Promise<UserSettings> {
  const row = await db.prepare("SELECT theme, language FROM user WHERE id = ?1").bind(userId).first<UserSettings>();
  return { theme: row?.theme ?? null, language: row?.language ?? null };
}

/** The language of a mail: the account's, else what the requesting device asks for. */
export async function mailLanguage(env: Env, userId: string | undefined, request?: Request): Promise<Language> {
  const language = userId ? (await readUserSettings(env.DB, userId)).language : null;
  if (language) return language;
  const accepted = request?.headers.get("Accept-Language")?.trim().toLowerCase() ?? "";
  return accepted === "" || accepted === "*" || accepted.startsWith("ja") ? "ja" : "en";
}

export const userSettingsRoutes = new Hono<AppContext>();

userSettingsRoutes.get("/me", async (c) =>
  c.json({ data: { ...c.get("user"), settings: await readUserSettings(c.env.DB, c.get("user").id) } }));

// Changes the fields that are present and leaves the others.
userSettingsRoutes.put("/account/settings", async (c) => {
  const body = await c.req.json<{ theme?: unknown; language?: unknown } | null>().catch(() => null);
  const { theme, language } = body ?? {};
  const valid = (theme !== undefined || language !== undefined)
    && (theme === undefined || THEMES.includes(theme))
    && (language === undefined || LANGUAGES.includes(language));
  if (!valid) return c.json({ error: { code: "invalid_settings", message: "Unknown theme or language" } }, 400);
  await c.env.DB
    .prepare("UPDATE user SET theme = COALESCE(?2, theme), language = COALESCE(?3, language) WHERE id = ?1")
    .bind(c.get("user").id, theme ?? null, language ?? null)
    .run();
  return c.json({ data: await readUserSettings(c.env.DB, c.get("user").id) });
});
