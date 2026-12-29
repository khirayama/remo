import { DatabaseSync } from "node:sqlite";
import { beforeEach, describe, expect, it, vi } from "vitest";
import { app } from "../src/index";
import { d1, migrate } from "./support/sqlite-d1";

const WEB = "https://remo.example";
const PASSWORD = "first password";

let env: Record<string, unknown>;
let mails: string[];
let pending: Promise<unknown>[];

beforeEach(() => {
  const database = new DatabaseSync(":memory:");
  database.exec("PRAGMA foreign_keys = ON");
  migrate(database, "", "9999");
  env = {
    DB: d1(database),
    APP_ENV: "development",
    APP_PUBLIC_URL: "https://api.remo.example",
    WEB_APP_URL: WEB,
    CORS_ALLOWED_ORIGINS: WEB,
    BETTER_AUTH_TRUSTED_ORIGINS: WEB,
  };
  mails = [];
  pending = [];
  vi.spyOn(console, "info").mockImplementation((text: string) => void mails.push(text));
});

const context = {
  waitUntil: (promise: Promise<unknown>) => void pending.push(promise),
  passThroughOnException() {},
} as unknown as ExecutionContext;

async function send(method: string, path: string, options: { token?: string; body?: unknown; language?: string } = {}) {
  const response = await app.request(path, {
    method,
    headers: {
      "Content-Type": "application/json",
      ...(options.token ? { Authorization: `Bearer ${options.token}` } : { Origin: WEB }),
      ...(options.language ? { "Accept-Language": options.language } : {}),
    },
    body: options.body === undefined ? undefined : JSON.stringify(options.body),
  }, env as never, context);
  await Promise.all(pending);
  return response;
}

async function signIn(email: string, password = PASSWORD, action = "sign-in"): Promise<string> {
  const response = await send("POST", `/api/auth/${action}/email`, { body: { email, password, name: "a" } });
  expect(response.status).toBe(200);
  return response.headers.get("set-auth-token")!;
}

const signUp = (email: string) => signIn(email, PASSWORD, "sign-up");
const errorOf = async (response: Response) =>
  [response.status, ((await response.json()) as { error: { code: string } }).error.code];
const me = async (token: string) =>
  ((await (await send("GET", "/api/v1/me", { token })).json()) as { data: { email: string; settings: unknown } }).data;
const mailTo = (address: string) => mails.find((mail) => mail.startsWith(`[remo] mail to ${address}:`));

describe("email change", () => {
  it("moves the account when the link in the mail to the new address is opened", async () => {
    const token = await signUp("old@example.com");
    const body = { newEmail: "new@example.com", password: PASSWORD };
    expect((await send("POST", "/api/v1/account/email", { token, body })).status).toBe(204);
    expect((await me(token)).email).toBe("old@example.com");
    expect(mailTo("old@example.com")).toContain("メールアドレスの変更を受け付けました");

    const link = new URL(/https:\S+/.exec(mailTo("new@example.com")!)![0]);
    const opened = await send("GET", link.pathname + link.search);
    expect(opened.status).toBe(302);
    expect(opened.headers.get("Location")).toBe(`${WEB}/?email-change=done`);
    expect((await me(token)).email).toBe("new@example.com");
    await signIn("new@example.com");
  });

  it("refuses a wrong password, a bad address and the current one", async () => {
    const token = await signUp("old@example.com");
    const change = (body: unknown, as: string | undefined = token) => send("POST", "/api/v1/account/email", { token: as, body });
    expect(await errorOf(await change({ newEmail: "new@example.com" }))).toEqual([400, "password_required"]);
    expect(await errorOf(await change({ newEmail: "new@example.com", password: "wrong password" }))).toEqual([400, "invalid_password"]);
    expect(await errorOf(await change({ newEmail: "new", password: PASSWORD }))).toEqual([400, "invalid_email"]);
    expect(await errorOf(await change({ newEmail: "OLD@example.com", password: PASSWORD }))).toEqual([400, "same_email"]);
    expect(await errorOf(await change({ newEmail: "new@example.com", password: PASSWORD }, "nobody"))).toEqual([401, "unauthorized"]);
    expect(mails).toEqual([]);
  });

  it("does not tell that an address is in use", async () => {
    await signUp("other@example.com");
    const token = await signUp("old@example.com");
    const body = { newEmail: "other@example.com", password: PASSWORD };
    expect((await send("POST", "/api/v1/account/email", { token, body })).status).toBe(204);
    expect(mailTo("other@example.com")).toBeUndefined();
  });

  it("writes the mails in the account's language, else in the device's", async () => {
    const token = await signUp("old@example.com");
    const change = (language: string) =>
      send("POST", "/api/v1/account/email", { token, language, body: { newEmail: "new@example.com", password: PASSWORD } });
    await change("en-US,en;q=0.9");
    expect(mailTo("new@example.com")).toContain("Confirm your email address");
    expect(mailTo("old@example.com")).toContain("is being changed");
    mails = [];
    await send("PUT", "/api/v1/account/settings", { token, body: { language: "ja" } });
    await change("en-US,en;q=0.9");
    expect(mailTo("new@example.com")).toContain("メールアドレスの確認");
  });
});

describe("password change", () => {
  it("keeps this session and ends the others", async () => {
    const token = await signUp("a@example.com");
    const other = await signIn("a@example.com");
    const body = { currentPassword: PASSWORD, newPassword: "second password" };
    expect((await send("POST", "/api/v1/account/password", { token, body })).status).toBe(204);
    expect((await send("GET", "/api/v1/me", { token })).status).toBe(200);
    expect((await send("GET", "/api/v1/me", { token: other })).status).toBe(401);
    await signIn("a@example.com", "second password");
  });

  it("refuses a wrong current password and a short new one", async () => {
    const token = await signUp("a@example.com");
    const change = (body: unknown) => send("POST", "/api/v1/account/password", { token, body });
    expect(await errorOf(await change({ newPassword: "second password" }))).toEqual([400, "password_required"]);
    expect(await errorOf(await change({ currentPassword: "wrong password", newPassword: "second password" }))).toEqual([400, "invalid_password"]);
    expect(await errorOf(await change({ currentPassword: PASSWORD, newPassword: "short" }))).toEqual([400, "password_too_short"]);
  });
});

it("does not expose Better Auth's own account routes", async () => {
  const token = await signUp("a@example.com");
  for (const path of ["change-email", "change-password", "delete-user"]) {
    expect((await send("POST", `/api/auth/${path}`, { token, body: {} })).status).toBe(404);
  }
});

it("deletes the account only with the right password", async () => {
  const token = await signUp("a@example.com");
  const remove = (password: string) => send("POST", "/api/v1/account/delete", { token, body: { password } });
  expect(await errorOf(await remove("wrong password"))).toEqual([400, "invalid_password"]);
  expect((await remove(PASSWORD)).status).toBe(204);
  expect((await send("GET", "/api/v1/me", { token })).status).toBe(401);
});

it("keeps the theme and the language with the account", async () => {
  const token = await signUp("a@example.com");
  const change = (body: unknown) => send("PUT", "/api/v1/account/settings", { token, body });
  expect((await me(token)).settings).toEqual({ theme: null, language: null });
  expect(await (await change({ theme: "dark" })).json()).toEqual({ data: { theme: "dark", language: null } });
  expect(await (await change({ language: "en" })).json()).toEqual({ data: { theme: "dark", language: "en" } });
  expect((await me(token)).settings).toEqual({ theme: "dark", language: "en" });
  for (const body of [{}, null, { theme: "blue" }, { language: "fr" }, { theme: null }]) {
    expect(await errorOf(await change(body))).toEqual([400, "invalid_settings"]);
  }
  expect((await send("PUT", "/api/v1/account/settings", { body: { theme: "dark" } })).status).toBe(401);
});
