import { fileURLToPath } from "node:url";
import { cloudflare } from "@cloudflare/vite-plugin";
import { defineConfig } from "vite";

export default defineConfig({
  // The Worker's `Env` is written by hand in src/env.ts.
  plugins: [cloudflare({ types: { generate: false } })],
  publicDir: false,
  resolve: {
    alias: {
      // The MCP tools run the web app's timeline algorithm (src/types/timeline-map.d.ts).
      "@remo/timeline-map": fileURLToPath(new URL("../web/src/timeline-map.ts", import.meta.url)),
    },
  },
  // The Worker answers CORS itself; Vite must not answer preflights for it.
  server: { host: "127.0.0.1", port: 8787, strictPort: true, cors: false },
});
