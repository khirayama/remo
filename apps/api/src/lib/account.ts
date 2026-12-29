import { Hono, type Context } from "hono";
import { isAPIError } from "better-auth/api";
import { getBetterAuth } from "../betterAuth";
import type { Env } from "../env";
import { emailChangeNotice, sendMail } from "./mail";
import { mailLanguage } from "./user-settings";

// Every change here requires the current password, whatever the session age.
// Better Auth authenticates the requests itself, against D1 rather than the
// session cookie cache; its own routes for them are not exposed (index.ts).
export const accountRoutes = new Hono<{ Bindings: Env }>();

type AccountContext = Context<{ Bindings: Env }>;

async function readBody(c: AccountContext): Promise<Record<string, unknown>> {
  return (await c.req.json<Record<string, unknown> | null>().catch(() => null)) ?? {};
}

const textOf = (value: unknown) => typeof value === "string" ? value : "";

const passwordRequired = (c: AccountContext) =>
  c.json({ error: { code: "password_required", message: "password is required" } }, 400);

const unauthorized = (c: AccountContext) =>
  c.json({ error: { code: "unauthorized", message: "Authentication required" } }, 401);

// A wrong password is a 400: clients sign out on a 401.
function accountError(c: AccountContext, error: unknown, fallback: string) {
  if (!isAPIError(error)) throw error;
  if (error.statusCode === 401) return unauthorized(c);
  switch (error.body?.code) {
    case "INVALID_PASSWORD":
      return c.json({ error: { code: "invalid_password", message: "Password is incorrect" } }, 400);
    case "PASSWORD_TOO_SHORT":
    case "PASSWORD_TOO_LONG":
      return c.json({ error: { code: error.body.code.toLowerCase(), message: error.body.message } }, 400);
    default:
      return c.json({ error: { code: fallback, message: error.body?.message ?? "The account could not be changed" } }, 400);
  }
}

// Mails a confirmation link to the new address; the account moves when it is
// opened. An address that is already in use gets the same answer.
accountRoutes.post("/account/email", async (c) => {
  const body = await readBody(c);
  const password = textOf(body.password);
  const newEmail = textOf(body.newEmail).trim();
  if (!password) return passwordRequired(c);
  if (!/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(newEmail)) {
    return c.json({ error: { code: "invalid_email", message: "newEmail is not an email address" } }, 400);
  }

  const { api } = getBetterAuth(c.env);
  const headers = c.req.raw.headers;
  try {
    const session = await api.getSession({ headers, query: { disableCookieCache: true } });
    if (!session) return unauthorized(c);
    if (newEmail.toLowerCase() === session.user.email) {
      return c.json({ error: { code: "same_email", message: "This is already the account's address" } }, 400);
    }
    await api.verifyPassword({ body: { password }, headers });
    await api.changeEmail({
      body: { newEmail, callbackURL: c.env.WEB_APP_URL ? new URL("/?email-change=done", c.env.WEB_APP_URL).href : undefined },
      headers,
      // The mail follows its Accept-Language.
      request: c.req.raw,
    });
    const language = await mailLanguage(c.env, session.user.id, c.req.raw);
    c.executionCtx.waitUntil(sendMail(c.env, session.user.email, emailChangeNotice(language)));
    return c.body(null, 204);
  } catch (error) {
    return accountError(c, error, "email_change_failed");
  }
});

// Signs out everywhere else. This session stays, with its token: replacing it
// would sign the app out if the answer got lost or a sync was on its way.
accountRoutes.post("/account/password", async (c) => {
  const body = await readBody(c);
  const currentPassword = textOf(body.currentPassword);
  if (!currentPassword) return passwordRequired(c);

  const { api } = getBetterAuth(c.env);
  const headers = c.req.raw.headers;
  try {
    await api.changePassword({ body: { currentPassword, newPassword: textOf(body.newPassword) }, headers });
    await api.revokeOtherSessions({ headers });
    return c.body(null, 204);
  } catch (error) {
    return accountError(c, error, "password_change_failed");
  }
});

// Removes the user's timeline, sessions, accounts and user row.
accountRoutes.post("/account/delete", async (c) => {
  const password = textOf((await readBody(c)).password);
  if (!password) return passwordRequired(c);

  try {
    const { headers } = await getBetterAuth(c.env).api.deleteUser({
      body: { password },
      headers: c.req.raw.headers,
      returnHeaders: true,
    });
    const response = c.body(null, 204);
    // Clears the session cookies for browser clients.
    for (const cookie of headers.getSetCookie()) response.headers.append("Set-Cookie", cookie);
    return response;
  } catch (error) {
    return accountError(c, error, "account_delete_failed");
  }
});
