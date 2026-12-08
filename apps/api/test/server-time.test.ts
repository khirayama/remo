/// <reference types="node" />
import { DatabaseSync } from "node:sqlite";
import { describe, expect, it, vi } from "vitest";
import { app } from "../src/index";
import { d1, migrate } from "./support/sqlite-d1";

const ORIGIN = "https://web.example.com";

function bindings() {
  const database = new DatabaseSync(":memory:");
  migrate(database, "", "9999");
  return {
    DB: d1(database),
    APP_ENV: "development",
    CORS_ALLOWED_ORIGINS: ORIGIN,
    BETTER_AUTH_SECRET: "test-secret-test-secret-test-secret",
    BETTER_AUTH_URL: "http://localhost",
  } as never;
}

async function serverTime(path: string, init: RequestInit = {}, env: never = bindings()) {
  const before = Date.now();
  const response = await app.request(path, init, env);
  const value = response.headers.get("X-Remo-Server-Time");
  expect(value).toMatch(/^\d+$/);
  expect(Number(value)).toBeGreaterThanOrEqual(before);
  expect(Number(value)).toBeLessThanOrEqual(Date.now());
  return response;
}

const json = (body: unknown, headers: Record<string, string> = {}): RequestInit => ({
  method: "POST",
  headers: { "Content-Type": "application/json", ...headers },
  body: JSON.stringify(body),
});

describe("server time header", () => {
  it("is on successful responses and exposed to the allowed web origin", async () => {
    const response = await serverTime("/api/v1/health", { headers: { Origin: ORIGIN } });
    expect(response.status).toBe(200);
    expect(response.headers.get("Access-Control-Expose-Headers")).toContain("X-Remo-Server-Time");
  });

  it("is on a CORS preflight", async () => {
    const response = await serverTime("/api/v1/events/batch", {
      method: "OPTIONS",
      headers: { Origin: ORIGIN, "Access-Control-Request-Method": "POST" },
    });
    expect(response.status).toBe(204);
  });

  it("is on rejections and unknown paths", async () => {
    expect((await serverTime("/api/v1/me")).status).toBe(401);
    expect((await serverTime("/api/v1/events/batch", json({}))).status).toBe(403);
    expect((await serverTime("/nowhere")).status).toBe(404);
    expect((await serverTime("/api/v1/account/delete", json({ password: "x".repeat(2 * 1024 * 1024) }, { Authorization: "Bearer t" }))).status).toBe(413);
  });

  it("is on auth routes and the MCP endpoint", async () => {
    expect((await serverTime("/api/auth/ok")).status).toBe(200);
    expect((await serverTime("/api/auth/delete-user", json({}))).status).toBe(404);
    expect((await serverTime("/api/mcp", json({ jsonrpc: "2.0", id: 1, method: "tools/list" }))).status).toBe(401);
  });

  it("is on an unexpected failure", async () => {
    const logged = vi.spyOn(console, "error").mockImplementation(() => {});
    const broken = { APP_ENV: "development", CORS_ALLOWED_ORIGINS: "" } as never;
    expect((await serverTime("/api/v1/me", { headers: { Authorization: "Bearer t" } }, broken)).status).toBe(500);
    logged.mockRestore();
  });
});
