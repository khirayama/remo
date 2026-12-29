import { drizzleAdapter } from "@better-auth/drizzle-adapter";
import { betterAuth } from "better-auth";
import { bearer } from "better-auth/plugins";
import { drizzle } from "drizzle-orm/d1";
import type { Env } from "./env";
import { authSchema } from "./auth-schema";
import { confirmAddressMail, passwordResetMail, sendMail } from "./lib/mail";
import { queuePhotoCleanup } from "./lib/photos";
import { mailLanguage } from "./lib/user-settings";

function splitCsv(value?: string): string[] {
  return (value ?? "")
    .split(",")
    .map((item) => item.trim())
    .filter(Boolean);
}

const instances = new WeakMap<Env, ReturnType<typeof createBetterAuth>>();

// Reuse one Better Auth instance per isolate instead of rebuilding it on every
// authenticated request.
export function getBetterAuth(env: Env) {
  let auth = instances.get(env);
  if (!auth) {
    auth = createBetterAuth(env);
    instances.set(env, auth);
  }
  return auth;
}

// After confirming the address the browser is sent to the web app instead of
// the API origin, which has no page to show. An email change names its own page.
function verificationUrl(env: Env, url: string): string {
  if (!env.WEB_APP_URL) return url;
  try {
    const parsed = new URL(url);
    if (parsed.searchParams.get("callbackURL")?.startsWith(env.WEB_APP_URL)) return url;
    parsed.searchParams.set("callbackURL", env.WEB_APP_URL);
    return parsed.toString();
  } catch {
    return url;
  }
}

function createBetterAuth(env: Env) {
  const db = drizzle(env.DB);
  const trustedOrigins = splitCsv(env.BETTER_AUTH_TRUSTED_ORIGINS);
  const secret = env.BETTER_AUTH_SECRET ?? (
    env.APP_ENV === "development"
      ? "local-development-only-remo-secret"
      : (() => { throw new Error("BETTER_AUTH_SECRET is required in production"); })()
  );

  const requireVerification = env.REQUIRE_EMAIL_VERIFICATION === "true";
  const disableSignUp = env.DISABLE_SIGNUP === "true";

  return betterAuth({
    secret,
    baseURL: env.APP_PUBLIC_URL ?? "http://localhost:8787",
    trustedOrigins,
    database: drizzleAdapter(db, { provider: "sqlite", schema: authSchema }),
    plugins: [bearer()],
    user: {
      // Only reachable through POST /api/v1/account/email, which requires the
      // password. The address changes when the mailed link is opened.
      changeEmail: { enabled: true },
      deleteUser: {
        // Only reachable through POST /api/v1/account/delete, which requires
        // the password. The timeline is removed explicitly instead of relying
        // on the foreign-key cascade.
        enabled: true,
        beforeDelete: async (user) => {
          await env.DB.batch([
            queuePhotoCleanup(env.DB, `${user.id}/`, null),
            env.DB.prepare("DELETE FROM photo_preview WHERE user_id = ?1").bind(user.id),
            env.DB.prepare("DELETE FROM life_event WHERE user_id = ?1").bind(user.id),
            env.DB.prepare("DELETE FROM location_sample_index WHERE user_id = ?1").bind(user.id),
            env.DB.prepare("DELETE FROM location_chunk WHERE user_id = ?1").bind(user.id),
            env.DB.prepare("DELETE FROM place WHERE user_id = ?1").bind(user.id),
            env.DB.prepare("DELETE FROM timeline_correction WHERE user_id = ?1").bind(user.id),
            env.DB.prepare("DELETE FROM sleep_session WHERE user_id = ?1").bind(user.id),
            env.DB.prepare("DELETE FROM api_token WHERE user_id = ?1").bind(user.id),
            env.DB.prepare("DELETE FROM user_sync_state WHERE user_id = ?1").bind(user.id),
          ]);
        },
      },
    },
    advanced: {
      useSecureCookies: env.APP_ENV === "production",
      // The web app reaches the API through its own origin (the web Worker
      // proxies /api/*), so the session cookie is first-party and Lax keeps it
      // off cross-site requests. Native clients use bearer tokens.
      defaultCookieAttributes: { sameSite: "lax" as const, secure: env.APP_ENV === "production" },
    },
    session: {
      expiresIn: 60 * 60 * 24 * 30,
      updateAge: 60 * 60 * 24,
      // A signed session_data cookie lets repeated sync requests skip the
      // session/user reads. Better Auth discards it when its token does not
      // match the session token, and a revoked session stays usable for at
      // most maxAge.
      cookieCache: { enabled: true, maxAge: 5 * 60 },
    },
    emailAndPassword: {
      enabled: true,
      // Useful for a private deployment. Public deployments can leave this off
      // and rely on the per-IP auth limiter plus the per-account storage quotas.
      disableSignUp,
      // A reset proves control of the mailbox, not that existing sessions are
      // trustworthy. Expire them together with the old password.
      revokeSessionsOnPasswordReset: true,
      // Off by default: turning it on needs working mail delivery, and it
      // makes existing accounts confirm their address at the next sign-in.
      requireEmailVerification: requireVerification,
      sendResetPassword: async ({ user, url }, request) => {
        await sendMail(env, user.email, passwordResetMail(await mailLanguage(env, user.id, request), url));
      },
    },
    emailVerification: {
      sendOnSignUp: requireVerification,
      sendOnSignIn: requireVerification,
      autoSignInAfterVerification: true,
      sendVerificationEmail: async ({ user, url }, request) => {
        const language = await mailLanguage(env, user.id, request);
        await sendMail(env, user.email, confirmAddressMail(language, verificationUrl(env, url)));
      },
    },
  });
}
