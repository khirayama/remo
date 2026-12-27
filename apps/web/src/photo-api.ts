import { UnauthorizedError } from "./life-api";
import { loadPhotoPreview, makeBackupThumbnail } from "./photo-storage";

import { apiBaseURL as baseURL } from "./api-base";

/**
 * What became of one preview upload: `uploaded` is done, `skip` is a preview
 * this record cannot upload now (the rest of the pass goes on), `full` is a
 * `skip` because of a storage limit, which the user is told about, and `retry`
 * means this pass should stop and try again later.
 */
export type PreviewUploadResult = "uploaded" | "skip" | "full" | "retry";

/** How the upload pass treats a status the server answered with. */
export function previewUploadOutcome(status: number): PreviewUploadResult {
  if (status >= 200 && status < 300) return "uploaded";
  // 507 is a storage limit (of the account or of this record): trying again
  // now cannot change it, and other previews may still fit.
  if (status === 507) return "full";
  // A rate limit or a server fault affects every upload of this pass. Any
  // other refusal (the record is unknown, the image is too large) is about
  // this one preview.
  return status === 429 || status >= 500 ? "retry" : "skip";
}

export async function uploadPhotoPreview(storageId: string, eventId: string): Promise<PreviewUploadResult> {
  const stored = await loadPhotoPreview(storageId, eventId);
  if (!stored) return "skip";
  // A video whose poster frame could not be drawn kept the video itself as its
  // preview. There is no image to back up, and retrying would leave the backup
  // pending forever, so it counts as done.
  if (stored.type.startsWith("video/")) return "uploaded";
  const blob = await makeBackupThumbnail(stored);
  if (!blob) return "skip";
  const hash = await crypto.subtle.digest("SHA-256", await blob.arrayBuffer());
  const digest = Array.from(new Uint8Array(hash), (byte) => byte.toString(16).padStart(2, "0")).join("");
  const response = await fetch(`${baseURL}/api/v1/photos/${encodeURIComponent(eventId)}/${digest}`, {
    method: "PUT", credentials: "include", headers: { "Content-Type": "image/jpeg" }, body: blob,
  });
  if (response.ok) return "uploaded";
  if (response.status === 401) throw new UnauthorizedError();
  return previewUploadOutcome(response.status);
}

export async function loadRemotePhotoPreview(eventId: string, signal?: AbortSignal): Promise<Blob | undefined> {
  const root = `${baseURL}/api/v1/photos/${encodeURIComponent(eventId)}`;
  const list = await fetch(root, { credentials: "include", signal });
  if (!list.ok) return undefined;
  const ids = (await list.json() as { data?: string[] }).data;
  if (!ids?.length) return undefined;
  const response = await fetch(`${root}/${encodeURIComponent(ids[0])}`, { credentials: "include", signal });
  return response.ok ? response.blob() : undefined;
}

/** A backed-up preview. For a video its digest also names the video (docs/VIDEO-BACKUP.md). */
export type RemotePreview = { digest: string; blob: Blob };

export async function loadRemotePhotoPreviews(eventId: string, signal?: AbortSignal): Promise<RemotePreview[]> {
  const root = `${baseURL}/api/v1/photos/${encodeURIComponent(eventId)}`;
  const list = await fetch(root, { credentials: "include", signal });
  if (!list.ok) return [];
  const ids = (await list.json() as { data?: string[] }).data;
  const previews: RemotePreview[] = [];
  for (const id of ids ?? []) {
    if (signal?.aborted) break;
    const response = await fetch(`${root}/${encodeURIComponent(id)}`, { credentials: "include", signal });
    if (response.ok) previews.push({ digest: id, blob: await response.blob() });
  }
  return previews;
}

export type RemoteVideo = { clipUrl?: string; frameUrls: string[] };

type VideoMedia = {
  poster: string;
  frames: Array<{ positionMs: number; digest: string }>;
  clip: { digest: string } | null;
};

/** Where the backup serves the low-resolution clip and the still frames of one video. */
export async function loadRemoteVideo(eventId: string, poster: string, signal?: AbortSignal): Promise<RemoteVideo> {
  const root = `${baseURL}/api/v1/photos/${encodeURIComponent(eventId)}`;
  const response = await fetch(`${root}/videos`, { credentials: "include", signal });
  if (!response.ok) return { frameUrls: [] };
  const video = (await response.json() as { data?: VideoMedia[] }).data?.find((entry) => entry.poster === poster);
  return {
    ...(video?.clip ? { clipUrl: `${root}/${poster}/clip/${video.clip.digest}` } : {}),
    frameUrls: (video?.frames ?? []).map((frame) => `${root}/${poster}/frames/${frame.positionMs}/${frame.digest}`),
  };
}
