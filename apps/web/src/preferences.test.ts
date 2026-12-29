import { beforeEach, describe, expect, it, vi } from "vitest";
import { currentLanguage } from "./i18n";
import { choosePreference, currentPreferences, startPreferences, syncPreferences } from "./preferences";

let stored: Map<string, string>;
let account: { theme: string | null; language: string | null };
let online: boolean;
let puts: unknown[];

beforeEach(() => {
  stored = new Map();
  account = { theme: null, language: null };
  online = true;
  puts = [];
  vi.stubGlobal("navigator", { language: "ja-JP" });
  vi.stubGlobal("localStorage", {
    getItem: (key: string) => stored.get(key) ?? null,
    setItem: (key: string, value: string) => void stored.set(key, value),
    removeItem: (key: string) => void stored.delete(key),
  });
  vi.stubGlobal("fetch", vi.fn(async (url: string, init: RequestInit = {}) => {
    if (!online) throw new TypeError("offline");
    if (url.endsWith("/api/v1/me")) return Response.json({ data: { id: "u", settings: { ...account } } });
    expect(url).toMatch(/\/api\/v1\/account\/settings$/);
    const changes = JSON.parse(String(init.body)) as Partial<typeof account>;
    puts.push(changes);
    Object.assign(account, changes);
    return Response.json({ data: account });
  }));
  startPreferences();
});

describe("preferences", () => {
  it("follow the device until something is chosen", () => {
    expect(currentPreferences()).toEqual({});
    expect(currentLanguage()).toBe("ja");
    vi.stubGlobal("navigator", { language: "fr-FR" });
    startPreferences();
    expect(currentLanguage()).toBe("en");
  });

  it("are kept on the device without an account", async () => {
    await choosePreference({ language: "en" }, undefined);
    startPreferences();
    expect(currentPreferences()).toEqual({ language: "en" });
    expect(puts).toEqual([]);
  });

  it("take over the account's, and give it what it does not have", async () => {
    await choosePreference({ theme: "dark" }, undefined);
    await choosePreference({ language: "ja" }, undefined);
    account.language = "en";
    await syncPreferences("u");
    expect(currentPreferences()).toEqual({ theme: "dark", language: "en" });
    expect(puts).toEqual([{ theme: "dark" }]);
  });

  it("keep a choice made offline and save it later, to the same account only", async () => {
    account = { theme: "light", language: "ja" };
    await syncPreferences("u");
    online = false;
    await expect(choosePreference({ theme: "dark" }, "u")).rejects.toThrow();
    await expect(syncPreferences("u")).rejects.toThrow();
    expect(currentPreferences().theme).toBe("dark");
    online = true;
    await syncPreferences("other");
    expect(currentPreferences().theme).toBe("light");
    expect(puts).toEqual([]);

    online = false;
    await expect(choosePreference({ theme: "dark" }, "u")).rejects.toThrow();
    online = true;
    await syncPreferences("u");
    expect(account.theme).toBe("dark");
    account.theme = "light";
    await syncPreferences("u");
    expect(currentPreferences().theme).toBe("light");
  });

  it("ignore an answer that is older than a choice", async () => {
    account = { theme: "light", language: "ja" };
    const syncing = syncPreferences("u");
    await choosePreference({ theme: "dark" }, "u");
    await syncing;
    expect(currentPreferences().theme).toBe("dark");
    expect(account.theme).toBe("dark");
  });
});
