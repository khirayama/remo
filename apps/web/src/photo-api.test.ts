import { afterEach, describe, expect, it, vi } from "vitest";
import { loadRemoteVideo, previewUploadOutcome } from "./photo-api";

// A preview the server will not take must not stop the rest of the pass, but a
// rate limit or a server fault has to be retried later.
describe("photo preview upload results", () => {
  it("treats a 2xx as uploaded", () => {
    expect(previewUploadOutcome(200)).toBe("uploaded");
    expect(previewUploadOutcome(204)).toBe("uploaded");
  });

  it("stops the pass for a rate limit or a server fault", () => {
    for (const status of [429, 500, 502, 503]) expect(previewUploadOutcome(status)).toBe("retry");
  });

  it("skips a preview that cannot be uploaded now", () => {
    for (const status of [400, 404, 413, 415]) expect(previewUploadOutcome(status)).toBe("skip");
  });

  it("reports a storage limit without stopping the pass", () => {
    expect(previewUploadOutcome(507)).toBe("full");
  });
});

describe("backed-up video", () => {
  const poster = "a".repeat(64);
  const answer = (body: unknown, status = 200) => vi.stubGlobal("fetch", vi.fn(async () => new Response(JSON.stringify(body), { status })));
  afterEach(() => vi.unstubAllGlobals());

  it("points at the clip and the frames of the opened video only", async () => {
    answer({ data: [
      { poster: "b".repeat(64), frames: [{ positionMs: 1, digest: "x" }], clip: null },
      { poster, frames: [{ positionMs: 1000, digest: "f1" }, { positionMs: 3000, digest: "f2" }], clip: { digest: "c1", sizeBytes: 1, durationMs: 1 } },
    ] });
    const video = await loadRemoteVideo("a b", poster);
    expect(video.clipUrl).toMatch(new RegExp(`/api/v1/photos/a%20b/${poster}/clip/c1$`));
    expect(video.frameUrls.map((url) => url.split("/frames/")[1])).toEqual(["1000/f1", "3000/f2"]);
  });

  it("falls back to the poster when nothing else is backed up", async () => {
    answer({ data: [] });
    expect(await loadRemoteVideo("vid", poster)).toEqual({ frameUrls: [] });
    answer({ error: {} }, 404);
    expect(await loadRemoteVideo("vid", poster)).toEqual({ frameUrls: [] });
  });
});
