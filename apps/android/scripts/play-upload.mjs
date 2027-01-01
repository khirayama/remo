#!/usr/bin/env node
// Uploads an Android App Bundle to a Google Play test track through the
// Google Play Developer API, with a service account key. No dependencies.
//
//   node scripts/play-upload.mjs --credentials key.json --package com.remo.timeline \
//     --bundle app-release.aab [--mapping mapping.txt] [--track alpha] \
//     [--status completed] [--release-name 0.2.0] [--changes-not-sent-for-review]
//
// With --check, only confirms that the key can edit the app and that the track
// exists. Nothing is uploaded or changed.
//
// `alpha` is Play Console's default closed testing track. The first bundle of an
// app has to be uploaded in Play Console by hand; the API only adds to an app
// that already has one.

import { createSign } from "node:crypto";
import { readFile } from "node:fs/promises";
import { parseArgs } from "node:util";

const { values: args } = parseArgs({
  options: {
    check: { type: "boolean", default: false },
    credentials: { type: "string" },
    package: { type: "string" },
    bundle: { type: "string" },
    mapping: { type: "string" },
    track: { type: "string", default: "alpha" },
    status: { type: "string", default: "completed" },
    "release-name": { type: "string" },
    "changes-not-sent-for-review": { type: "boolean", default: false },
  },
});

for (const name of ["credentials", "package", ...(args.check ? [] : ["bundle"])]) {
  if (!args[name]) fail(`--${name} is required`);
}
if (!["completed", "draft"].includes(args.status)) {
  fail("--status must be completed or draft (draft until the app's first Play review is done)");
}

const api = "https://androidpublisher.googleapis.com/androidpublisher/v3/applications";
const uploadApi = "https://androidpublisher.googleapis.com/upload/androidpublisher/v3/applications";
const app = encodeURIComponent(args.package);

const token = await accessToken(JSON.parse(await readFile(args.credentials, "utf8")));

const edit = await call("POST", `${api}/${app}/edits`);
const editPath = `${app}/edits/${encodeURIComponent(edit.id)}`;

if (args.check) {
  await call("GET", `${api}/${editPath}/tracks/${encodeURIComponent(args.track)}`);
  await call("DELETE", `${api}/${editPath}`);
  console.log(`Google Play access to ${args.package} (${args.track} track) is ready`);
  process.exit(0);
}

console.log(`Uploading ${args.bundle}`);
const bundle = await call("POST", `${uploadApi}/${editPath}/bundles?uploadType=media`, {
  body: await readFile(args.bundle),
  contentType: "application/octet-stream",
});
console.log(`Uploaded versionCode ${bundle.versionCode}`);

if (args.mapping) {
  await call(
    "POST",
    `${uploadApi}/${editPath}/apks/${bundle.versionCode}/deobfuscationFiles/proguard?uploadType=media`,
    { body: await readFile(args.mapping), contentType: "application/octet-stream" },
  );
  console.log("Uploaded R8 mapping");
}

const release = { versionCodes: [String(bundle.versionCode)], status: args.status };
if (args["release-name"]) release.name = args["release-name"];
await call("PUT", `${api}/${editPath}/tracks/${encodeURIComponent(args.track)}`, {
  json: { track: args.track, releases: [release] },
});

const query = args["changes-not-sent-for-review"] ? "?changesNotSentForReview=true" : "";
await call("POST", `${api}/${editPath}:commit${query}`);
console.log(`Released versionCode ${bundle.versionCode} to the ${args.track} track (${args.status})`);

async function accessToken(key) {
  const now = Math.floor(Date.now() / 1000);
  const tokenUri = key.token_uri ?? "https://oauth2.googleapis.com/token";
  const encode = (value) => Buffer.from(JSON.stringify(value)).toString("base64url");
  const unsigned = `${encode({ alg: "RS256", typ: "JWT" })}.${encode({
    iss: key.client_email,
    scope: "https://www.googleapis.com/auth/androidpublisher",
    aud: tokenUri,
    iat: now,
    exp: now + 3600,
  })}`;
  const signature = createSign("RSA-SHA256").update(unsigned).sign(key.private_key, "base64url");
  const response = await fetch(tokenUri, {
    method: "POST",
    headers: { "Content-Type": "application/x-www-form-urlencoded" },
    body: new URLSearchParams({
      grant_type: "urn:ietf:params:oauth:grant-type:jwt-bearer",
      assertion: `${unsigned}.${signature}`,
    }),
  });
  const body = await response.json().catch(() => ({}));
  if (!response.ok || !body.access_token) {
    fail(`Service account sign-in failed (${response.status}): ${JSON.stringify(body)}`);
  }
  return body.access_token;
}

async function call(method, url, { json, body, contentType } = {}) {
  const headers = { Authorization: `Bearer ${token}` };
  if (json !== undefined) {
    headers["Content-Type"] = "application/json";
    body = JSON.stringify(json);
  } else if (contentType) {
    headers["Content-Type"] = contentType;
  }
  const response = await fetch(url, { method, headers, body });
  const text = await response.text();
  if (!response.ok) {
    const path = new URL(url).pathname.replace(/^.*\/applications\//, "");
    fail(`${method} ${path} failed (${response.status}): ${text}`);
  }
  return text ? JSON.parse(text) : {};
}

function fail(message) {
  console.error(`play-upload: ${message}`);
  process.exit(1);
}
