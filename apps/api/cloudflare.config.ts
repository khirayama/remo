import { bindings, defineConfig, triggers } from "cf/config";

const rateLimit = (namespace: string, limit: number) =>
  bindings.rateLimit({ namespace, simple: { limit, period: 60 } });

const shared = {
  compatibilityDate: "2026-09-18",
  compatibilityFlags: ["nodejs_compat"],
  entrypoint: "src/index.ts",
  observability: { enabled: true },
};

// `production` is chosen only by `--mode production` (and by `cf build` / `cf deploy`,
// whose default mode it is). Everything else gets the local setup.
export default defineConfig(({ mode }) => ({
  accountId: "3be94fe02250b737f7a9dcec19a3be39",
  worker: mode === "production" ? production : development,
}));

const development = {
  ...shared,
  name: "remo-api-dev",
  env: {
    DB: bindings.d1({ name: "remo-db", id: "00000000-0000-4000-8000-000000000000" }),
    PHOTO_PREVIEWS: bindings.r2({ name: "remo-photo-previews-dev" }),
    AUTH_RATE_LIMITER: rateLimit("2001", 10),
    API_RATE_LIMITER: rateLimit("2002", 600),
    API_READ_RATE_LIMITER: rateLimit("2003", 3000),
    MCP_AUTH_RATE_LIMITER: rateLimit("2004", 3000),
    APP_ENV: bindings.text("development"),
    APP_PUBLIC_URL: bindings.text("http://localhost:8787"),
    CORS_ALLOWED_ORIGINS: bindings.text("http://localhost:5173,http://127.0.0.1:5173"),
    BETTER_AUTH_TRUSTED_ORIGINS: bindings.text(
      "http://localhost:5173,http://127.0.0.1:5173,remo://auth",
    ),
    // Read from .dev.vars. Only names declared here are passed to the Worker, and
    // .dev.vars cannot override the text values above.
    BETTER_AUTH_SECRET: bindings.secret(),
    RESEND_API_KEY: bindings.secret(),
    MAIL_FROM: bindings.secret(),
    REQUIRE_EMAIL_VERIFICATION: bindings.secret(),
    DISABLE_SIGNUP: bindings.secret(),
    WEB_APP_URL: bindings.secret(),
  },
};

const production = {
  ...shared,
  name: "remo-api",
  triggers: [triggers.scheduled({ schedule: "17 * * * *" })],
  env: {
    DB: bindings.d1({ name: "remo-db", id: "22479f90-3b69-4a78-94cc-d947ad555d53" }),
    PHOTO_PREVIEWS: bindings.r2({ name: "remo-photo-previews" }),
    AUTH_RATE_LIMITER: rateLimit("1001", 10),
    API_RATE_LIMITER: rateLimit("1002", 600),
    API_READ_RATE_LIMITER: rateLimit("1003", 3000),
    MCP_AUTH_RATE_LIMITER: rateLimit("1004", 3000),
    APP_ENV: bindings.text("production"),
    // Only origins this project serves. A host that is no longer ours
    // (an old Pages project name anyone can claim) must not be listed:
    // Better Auth redirects password-reset links to trusted origins.
    CORS_ALLOWED_ORIGINS: bindings.text(
      "https://remo-api.just-do-it-my-life.workers.dev,https://remo-web.just-do-it-my-life.workers.dev",
    ),
    APP_PUBLIC_URL: bindings.text("https://remo-api.just-do-it-my-life.workers.dev"),
    WEB_APP_URL: bindings.text("https://remo-web.just-do-it-my-life.workers.dev"),
    BETTER_AUTH_TRUSTED_ORIGINS: bindings.text(
      "https://remo-api.just-do-it-my-life.workers.dev,https://remo-web.just-do-it-my-life.workers.dev,remo://auth",
    ),
    // A deploy fails while it is not set. Optional secrets (see src/env.ts) are not
    // declared, because a declared secret is required; deploys keep them.
    BETTER_AUTH_SECRET: bindings.secret(),
  },
};
