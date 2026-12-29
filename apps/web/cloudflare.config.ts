import { bindings, defineConfig } from "cf/config";

export default defineConfig({
	accountId: "3be94fe02250b737f7a9dcec19a3be39",
	worker: {
		// `just deploy` can build for another Worker name.
		name: process.env.REMO_WEB_WORKER || "remo-web",
		compatibilityDate: "2026-09-18",
		entrypoint: "worker/index.ts",
		observability: {
			enabled: true,
		},
		assets: {
			notFoundHandling: "single-page-application",
			// Only API requests reach the Worker; static files are served directly.
			runWorkerFirst: ["/api/*"],
		},
		env: {
			// The production API worker (apps/api).
			API: bindings.worker({ worker: "remo-api" }),
			ASSETS: bindings.assets(),
		},
	},
});
