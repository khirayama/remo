#!/usr/bin/env node
// Waits until App Store Connect has processed an uploaded build, then gives it
// to the TestFlight groups in REMO_TESTFLIGHT_GROUPS (names, comma-separated).
// Builds for external groups are also submitted to Beta App Review. Without
// groups, only internal groups with automatic distribution get the build.
//
//   node scripts/testflight.mjs <version> <build>
//   node scripts/testflight.mjs --check    confirms the key, app and groups only
//
// Reads REMO_ASC_KEY_ID, REMO_ASC_ISSUER_ID and REMO_ASC_KEY_PATH. No dependencies.

import { createSign } from "node:crypto";
import { readFile } from "node:fs/promises";

const bundleId = "com.remo.timeline";
const api = "https://api.appstoreconnect.apple.com/v1";
const whatsNew = "最新の変更を含むテスト版です。不具合や気になった点は TestFlight のフィードバックから送ってください。";
const pollIntervalMs = 30_000;
const processingTimeoutMs = 90 * 60_000;

const checkOnly = process.argv[2] === "--check";
const [version, buildNumber] = process.argv.slice(2);
if (!checkOnly && (!version || !buildNumber)) fail("usage: testflight.mjs <version> <build> | --check");

const { REMO_ASC_KEY_ID: keyId, REMO_ASC_ISSUER_ID: issuerId, REMO_ASC_KEY_PATH: keyPath } = process.env;
if (!keyId || !issuerId || !keyPath) fail("Set REMO_ASC_KEY_ID, REMO_ASC_ISSUER_ID and REMO_ASC_KEY_PATH");
const privateKey = await readFile(keyPath, "utf8");
const groupNames = (process.env.REMO_TESTFLIGHT_GROUPS ?? "")
  .split(",")
  .map((name) => name.trim())
  .filter(Boolean);

const [app] = (await call("GET", `/apps?${query({ "filter[bundleId]": bundleId })}`)).data;
if (!app) fail(`App Store Connect has no app for ${bundleId}`);

const allGroups = (await call("GET", `/apps/${app.id}/betaGroups?limit=200`)).data;
const groups = groupNames.map((name) => {
  const group = allGroups.find((candidate) => candidate.attributes.name === name);
  if (!group) {
    const names = allGroups.map((candidate) => candidate.attributes.name).join(", ");
    fail(`No TestFlight group named "${name}" (existing: ${names || "none"})`);
  }
  return group;
});
if (groups.length === 0 && !allGroups.some(isAutomatic)) {
  fail("No TestFlight group would get the build. Turn on automatic distribution for an internal group, or set REMO_TESTFLIGHT_GROUPS");
}

if (checkOnly) {
  console.log(`App Store Connect access to ${bundleId} is ready (TestFlight: ${recipients()})`);
  process.exit(0);
}

const build = await processedBuild();

const externalGroups = groups.filter((group) => !group.attributes.isInternalGroup);
if (externalGroups.length > 0) await describeBuild();

const assignedGroups = groups.filter((group) => !isAutomatic(group));
if (assignedGroups.length > 0) {
  await call("POST", `/builds/${build.id}/relationships/betaGroups`, {
    data: assignedGroups.map((group) => ({ type: "betaGroups", id: group.id })),
  });
}
if (externalGroups.length > 0) await submitForBetaReview();

console.log(`Distributed ${version} (${buildNumber}) to TestFlight: ${recipients()}`);

function isAutomatic(group) {
  return group.attributes.isInternalGroup && group.attributes.hasAccessToAllBuilds;
}

function recipients() {
  const automatic = allGroups.filter(isAutomatic).map((group) => group.attributes.name);
  return [...new Set([...automatic, ...groupNames])].join(", ");
}

async function processedBuild() {
  const deadline = Date.now() + processingTimeoutMs;
  const filter = query({
    "filter[app]": app.id,
    "filter[version]": buildNumber,
    "filter[preReleaseVersion.version]": version,
    limit: "1",
  });
  while (Date.now() < deadline) {
    const [found] = (await call("GET", `/builds?${filter}`)).data;
    const state = found?.attributes.processingState;
    if (state === "VALID") return found;
    if (state === "FAILED" || state === "INVALID") fail(`Processing of ${version} (${buildNumber}) ended as ${state}`);
    console.log(`Waiting for App Store Connect to process ${version} (${buildNumber}): ${state ?? "not listed yet"}`);
    await new Promise((resolve) => setTimeout(resolve, pollIntervalMs));
  }
  fail(`${version} (${buildNumber}) was not processed within ${processingTimeoutMs / 60_000} minutes. Retry with \`just ios testflight\``);
}

// Beta App Review requires a "What to Test" text.
async function describeBuild() {
  const localizations = (await call("GET", `/builds/${build.id}/betaBuildLocalizations`)).data;
  if (localizations.length === 0) {
    await call("POST", "/betaBuildLocalizations", {
      data: {
        type: "betaBuildLocalizations",
        attributes: { locale: "ja", whatsNew },
        relationships: { build: { data: { type: "builds", id: build.id } } },
      },
    });
  }
  for (const { id } of localizations.filter((item) => !item.attributes.whatsNew)) {
    await call("PATCH", `/betaBuildLocalizations/${id}`, {
      data: { type: "betaBuildLocalizations", id, attributes: { whatsNew } },
    });
  }
}

async function submitForBetaReview() {
  const [existing] = (await call("GET", `/betaAppReviewSubmissions?${query({ "filter[build]": build.id })}`)).data;
  const submission =
    existing ??
    (
      await call("POST", "/betaAppReviewSubmissions", {
        data: {
          type: "betaAppReviewSubmissions",
          relationships: { build: { data: { type: "builds", id: build.id } } },
        },
      })
    ).data;
  console.log(`Beta App Review: ${submission.attributes.betaReviewState} (external testers get the build once approved)`);
}

function query(params) {
  return new URLSearchParams(params).toString();
}

function token() {
  const now = Math.floor(Date.now() / 1000);
  const encode = (value) => Buffer.from(JSON.stringify(value)).toString("base64url");
  const unsigned = `${encode({ alg: "ES256", kid: keyId, typ: "JWT" })}.${encode({
    iss: issuerId,
    iat: now,
    exp: now + 1200,
    aud: "appstoreconnect-v1",
  })}`;
  const signature = createSign("SHA256")
    .update(unsigned)
    .sign({ key: privateKey, dsaEncoding: "ieee-p1363" }, "base64url");
  return `${unsigned}.${signature}`;
}

async function call(method, path, json) {
  const response = await fetch(`${api}${path}`, {
    method,
    headers: { Authorization: `Bearer ${token()}`, "Content-Type": "application/json" },
    body: json && JSON.stringify(json),
    signal: AbortSignal.timeout(60_000),
  });
  const text = await response.text();
  if (!response.ok) fail(`${method} ${path.split("?")[0]} failed (${response.status}): ${text}`);
  return text ? JSON.parse(text) : {};
}

function fail(message) {
  console.error(`testflight: ${message}`);
  process.exit(1);
}
