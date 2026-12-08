#!/usr/bin/env node
// Drive the running Remo web app through the Chrome DevTools Protocol.
//
// Usage: node drive.mjs <command> [args...]
//
//   goto <url>                       Navigate the page and wait for load.
//   wait-for <selector> [timeoutMs]  Wait until the selector matches.
//   wait-text <text> [timeoutMs]     Wait until body.innerText contains text.
//   click <selector>                 Click the first element matching the selector.
//   click-text <text>                Click the first button/role=button/label containing text.
//   type <selector> <text>           Focus the input and insert text (React onChange fires).
//   upload <selector> <file>         Set a file input's files (dispatches change).
//   eval <expression>                Evaluate JS in the page and print JSON.
//   count <db> <store>               Count IndexedDB records (0 when the DB/store is absent).
//   text                             Print body.innerText.
//   screenshot <path>                Capture a 1280x900 PNG at 2x.
//
// Env: VERIFY_CDP_PORT (default 9223).
// Requires the stack from helpers/start.sh. No npm dependencies: uses Node's WebSocket.

import { mkdir, writeFile } from "node:fs/promises";
import { dirname, resolve } from "node:path";

const PORT = Number(process.env.VERIFY_CDP_PORT || 9223);
const DEFAULT_TIMEOUT_MS = 30_000;

function endpoint(path, method = "GET") {
  return fetch(`http://127.0.0.1:${PORT}${path}`, { method }).then(async (response) => {
    if (!response.ok) throw new Error(`${method} ${path} -> HTTP ${response.status}`);
    return response.json();
  });
}

async function pageTarget() {
  const targets = await endpoint("/json/list");
  const page = targets.find((target) => target.type === "page");
  if (page) return page;
  return endpoint("/json/new?about:blank", "PUT");
}

class CDP {
  constructor(socket) {
    this.socket = socket;
    this.nextId = 1;
    this.pending = new Map();
    socket.addEventListener("message", (event) => {
      const message = JSON.parse(event.data);
      if (!message.id) return;
      const pending = this.pending.get(message.id);
      if (!pending) return;
      this.pending.delete(message.id);
      if (message.error) pending.reject(new Error(`${pending.method}: ${message.error.message}`));
      else pending.resolve(message.result);
    });
  }

  static async connect(url) {
    const socket = new WebSocket(url);
    await new Promise((resolveOpen, rejectOpen) => {
      socket.addEventListener("open", resolveOpen, { once: true });
      socket.addEventListener("error", () => rejectOpen(new Error(`cannot connect to ${url}`)), { once: true });
    });
    return new CDP(socket);
  }

  send(method, params = {}) {
    const id = this.nextId++;
    return new Promise((resolveSend, rejectSend) => {
      this.pending.set(id, { resolve: resolveSend, reject: rejectSend, method });
      this.socket.send(JSON.stringify({ id, method, params }));
    });
  }

  close() {
    this.socket.close();
  }
}

async function evaluate(cdp, expression) {
  const { result, exceptionDetails } = await cdp.send("Runtime.evaluate", {
    expression,
    awaitPromise: true,
    returnByValue: true,
  });
  if (exceptionDetails) throw new Error(exceptionDetails.exception?.description ?? exceptionDetails.text);
  return result.value;
}

const sleep = (ms) => new Promise((resolveSleep) => setTimeout(resolveSleep, ms));

async function poll(check, timeoutMs, label) {
  const deadline = Date.now() + timeoutMs;
  let lastError;
  while (Date.now() < deadline) {
    try {
      const value = await check();
      if (value) return value;
    } catch (error) {
      lastError = error;
    }
    await sleep(250);
  }
  throw new Error(`timed out after ${timeoutMs}ms waiting for ${label}${lastError ? `: ${lastError.message}` : ""}`);
}

const json = (value) => JSON.stringify(value);

async function main() {
  const [command, ...args] = process.argv.slice(2);
  if (!command) throw new Error("usage: drive.mjs <command> [args...]");

  const target = await pageTarget();
  const cdp = await CDP.connect(target.webSocketDebuggerUrl);
  try {
    await cdp.send("Page.enable");
    await cdp.send("Runtime.enable");
    await cdp.send("DOM.enable");
    await cdp.send("Emulation.setDeviceMetricsOverride", {
      width: 1280,
      height: 900,
      deviceScaleFactor: 2,
      mobile: false,
    });

    switch (command) {
      case "goto": {
        const [url] = args;
        if (!url) throw new Error("goto needs a url");
        await cdp.send("Page.navigate", { url });
        await poll(() => evaluate(cdp, "document.readyState === 'complete'"), DEFAULT_TIMEOUT_MS, `load of ${url}`);
        console.log(json({ url: await evaluate(cdp, "location.href") }));
        break;
      }
      case "wait-for": {
        const [selector, timeout = String(DEFAULT_TIMEOUT_MS)] = args;
        await poll(
          () => evaluate(cdp, `!!document.querySelector(${json(selector)})`),
          Number(timeout),
          `selector ${selector}`,
        );
        console.log(json({ selector, found: true }));
        break;
      }
      case "wait-text": {
        const [text, timeout = String(DEFAULT_TIMEOUT_MS)] = args;
        if (!text) throw new Error("wait-text needs text");
        await poll(
          async () => (await evaluate(cdp, "document.body.innerText")).includes(text),
          Number(timeout),
          `text ${text}`,
        );
        console.log(json({ text, found: true }));
        break;
      }
      case "click": {
        const [selector] = args;
        const clicked = await evaluate(
          cdp,
          `(() => { const el = document.querySelector(${json(selector)}); if (!el) return false; el.click(); return true; })()`,
        );
        if (!clicked) throw new Error(`no element matches ${selector}`);
        console.log(json({ selector, clicked: true }));
        break;
      }
      case "click-text": {
        const [text] = args;
        if (!text) throw new Error("click-text needs text");
        const clicked = await evaluate(
          cdp,
          `(() => {
            const candidates = document.querySelectorAll('button, [role="button"], label');
            // Prefer the innermost match: an ancestor card also contains its buttons' text.
            const matches = [...candidates]
              .filter((node) => (node.innerText || "").includes(${json(text)}))
              .sort((a, b) => (a.innerText || "").length - (b.innerText || "").length);
            if (!matches.length) return false;
            matches[0].click();
            return true;
          })()`,
        );
        if (!clicked) throw new Error(`no button contains ${text}`);
        console.log(json({ text, clicked: true }));
        break;
      }
      case "type": {
        const [selector, text] = args;
        if (!selector || text === undefined) throw new Error("type needs <selector> <text>");
        const focused = await evaluate(
          cdp,
          `(() => { const el = document.querySelector(${json(selector)}); if (!el) return false; el.focus(); return true; })()`,
        );
        if (!focused) throw new Error(`no element matches ${selector}`);
        await cdp.send("Input.insertText", { text });
        console.log(json({ selector, typed: text }));
        break;
      }
      case "upload": {
        const [selector, file] = args;
        if (!selector || !file) throw new Error("upload needs <selector> <file>");
        const { root } = await cdp.send("DOM.getDocument", { depth: 0 });
        const { nodeId } = await cdp.send("DOM.querySelector", { nodeId: root.nodeId, selector });
        if (!nodeId) throw new Error(`no element matches ${selector}`);
        const path = resolve(file);
        await cdp.send("DOM.setFileInputFiles", { nodeId, files: [path] });
        console.log(json({ selector, file: path }));
        break;
      }
      case "eval": {
        const expression = args.join(" ");
        if (!expression) throw new Error("eval needs an expression");
        console.log(json(await evaluate(cdp, expression)));
        break;
      }
      case "count": {
        const [db, store] = args;
        if (!db || !store) throw new Error("count needs <db> <store>");
        const expression = `(async () => {
          const databases = await indexedDB.databases();
          if (!databases.some((entry) => entry.name === ${json(db)})) return 0;
          return await new Promise((resolveCount, rejectCount) => {
            const request = indexedDB.open(${json(db)});
            request.onerror = () => rejectCount(request.error);
            request.onsuccess = () => {
              const database = request.result;
              if (!database.objectStoreNames.contains(${json(store)})) { database.close(); resolveCount(0); return; }
              const counted = database.transaction(${json(store)}, "readonly").objectStore(${json(store)}).count();
              counted.onerror = () => rejectCount(counted.error);
              counted.onsuccess = () => { resolveCount(counted.result); database.close(); };
            };
          });
        })()`;
        console.log(json({ db, store, count: await evaluate(cdp, expression) }));
        break;
      }
      case "text": {
        process.stdout.write(`${await evaluate(cdp, "document.body.innerText")}\n`);
        break;
      }
      case "screenshot": {
        const [path] = args;
        if (!path) throw new Error("screenshot needs a path");
        const { data } = await cdp.send("Page.captureScreenshot", { format: "png" });
        const file = resolve(path);
        await mkdir(dirname(file), { recursive: true });
        await writeFile(file, Buffer.from(data, "base64"));
        console.log(json({ screenshot: file }));
        break;
      }
      default:
        throw new Error(`unknown command: ${command}`);
    }
  } finally {
    cdp.close();
  }
}

main().catch((error) => {
  console.error(`drive: ${error.message}`);
  process.exit(1);
});
