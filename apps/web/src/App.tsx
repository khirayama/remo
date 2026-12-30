import { ChangeEvent, FormEvent, KeyboardEvent, ReactNode, useCallback, useEffect, useId, useMemo, useRef, useState } from "react";
import L from "leaflet";
import "leaflet/dist/leaflet.css";
import { EmailChangeDialog, EmailChangedDialog, PasswordChangeDialog } from "./AccountDialogs";
import { ApiTokenDialog } from "./ApiTokenDialog";
import { authClient } from "./auth-client";
import { deleteAccount, deleteAllCloudData, SyncFailure, synchronizeEvents, UnauthorizedError } from "./life-api";
import { claimRecords, clearEvents, Correction, countUnsavedEvents, dateKey, downloadExport, ExportRange, ExportSummary, forgetAccount, lastBackupKey, LifeEvent, loadDayEvents, loadUploadedPhotos, localDeviceStorageId, migrateLegacyTimeline, newCorrection, Ownership, ownershipFor, Place, readImport, readImportExtras, rememberUploadedPhoto, replaceRecords, storeImported, storeImportExtras, summarizeRange } from "./life-log";
import { clearDirtyDays, countEvents, deleteLocalEvents, listRecordedDays, loadCorrections, loadDirtyDays, loadEvent, loadEventsInRange, loadRejectedEventIds, loadStoredPlaces, putLocalCorrections, putLocalEvents, putLocalPlace, requestPersistentStorage, storageUsage, StorageUsage } from "./timeline-db";
import { dayForKey, dayRange, shiftDay, weekDays } from "./day";
import { fetchSleepSessions, SleepSession } from "./sleep-api";
import { buildSheetItems, coverEntry, daySummary, sleepStartedBefore } from "./timeline-sheet";
import { readPhotoMetadata } from "./photo-metadata";
import { deleteAllPhotoPreviews, deletePhotoPreview, listLocalPhotoPreviewIds, loadPhotoPreview, makePhotoThumbnail, migratePhotoPreviews, savePhotoPreview } from "./photo-storage";
import { loadRemotePhotoPreview, loadRemotePhotoPreviews, loadRemoteVideo, uploadPhotoPreview, type RemoteVideo } from "./photo-api";
import { blockSync, holdSync } from "./sync-lock";
import { buildTimelineSnapshot, DEFAULT_PLACE_RADIUS_METERS, distanceMeters, findOutlierCandidates, matchPlace, MAX_PLACE_ANCHORS, OutlierCandidate, placeAnchors, TimelineCorrectionKind, PHOTO_LOCATION_SUGGESTION_WINDOW_MS, PhotoCluster, StayCluster, StayPlace, StayVisit, StayVisitHistory, STAY_PLACE_RADIUS_METERS, isEstimatedPhotoLocation, TimelineActivity, TimelineRenderSnapshot, UNTRACKED_GAP_MS, isMostlyUntracked, stayCircleRadiusMeters, suggestPhotoLocation } from "./timeline-map";
import { allStays, AllTimeStayPlace, buildAllTimeStayPlaces, detectDayStays, historyOf, parseStayIndexCache, refreshStayIndex, StayIndexCache, StaySummary, stayVisitHistoryFromStays } from "./stay-index";
import { deleteStayIndexCache, loadStayIndexCache, saveStayIndexCache } from "./stay-index-storage";
import { captureDecision, isFreshFix, isStationary } from "./capture-policy";
import { IconName } from "./icons";
import { LicensesDialog, type LicenseKind } from "./LicensesDialog";
import { activityDurationLabel, announce, AppMark, ConfirmDeleteDialog, Dialog, dayDate, elapsedStayLabel, formatBackupTime, formatDate, formatDayTime, formatDayTitle, formatDistance, formatTime, Icon, IconBadge, IconButton, mediaSummary, NumberBadge, prefersReducedMotion, SegmentedControl, SheetHandle, Spinner, Switch, TextField, useEscape, useModalFocus, weekdayLabel } from "./ui";
import { type Language, t, useLanguage } from "./i18n";
import { choosePreference, type Preferences, syncPreferences, type Theme, useDarkTheme, usePreferences } from "./preferences";

const NORMAL_INTERVAL_SECONDS = 10;
const STATIONARY_INTERVAL_SECONDS = 300; // 5 minutes
const STATIONARY_HISTORY_WINDOW_MS = 5 * 60 * 1000;
const MOVEMENT_DISTANCE_M = 75;
const MOVEMENT_SPEED_MPS = 1.2;
const CAPTURE_RUNNING_STATUS = "通常10秒／静止時5分で記録中";
const LOCATION_UNAVAILABLE_STATUS = "位置情報を取得できませんでした";

// Map colors shared with apps/android TimelineMap.kt / RouteRenderPath.kt.
// The dark map needs lighter marks to keep the same contrast.
const MAP_COLORS = {
  light: { route: "rgb(14, 133, 119)", focusRoute: "rgb(8, 94, 84)", stay: "rgb(47, 90, 69)" },
  dark: { route: "rgb(88, 203, 185)", focusRoute: "rgb(160, 235, 222)", stay: "rgb(134, 211, 169)" },
};

/** `from` blended toward `to` by `amount` (0 to 1); both are `rgb(r, g, b)`. */
function mixColor(from: string, to: string, amount: number) {
  const channels = (color: string) => color.match(/\d+/g)!.map(Number);
  const [a, b] = [channels(from), channels(to)];
  const t = Math.min(1, Math.max(0, amount));
  return `rgb(${a.map((value, index) => Math.round(value + (b[index] - value) * t)).join(", ")})`;
}
const DEFAULT_CENTER: [number, number] = [35.6812, 139.7671];
const MAP_MAX_ZOOM = 19;
// OpenStreetMap's own tile servers are for light use only; a production
// deployment sets VITE_MAP_TILE_URL (and its attribution) to a tile provider.
const TILE_URL = import.meta.env.VITE_MAP_TILE_URL || "https://{s}.tile.openstreetmap.org/{z}/{x}/{y}.png";
const TILE_ATTRIBUTION = import.meta.env.VITE_MAP_TILE_ATTRIBUTION || "© OpenStreetMap";
/** Remote previews are fetched a few at a time so a day with many photos does not flood the API. */
const REMOTE_PREVIEW_CONCURRENCY = 4;
/** Object URLs kept for previews: a few days' worth, so going back does not fetch them again. */
const PREVIEW_URL_LIMIT = 300;

/**
 * Frees the URLs of previews that left the screen, oldest first, and forgets
 * that they were loaded so a later visit loads them again. Returns whether any went.
 */
function trimPreviewUrls(urls: Map<string, string>, visible: Set<string>, attempted: Set<string>): boolean {
  let removed = false;
  for (const id of [...urls.keys()]) {
    if (urls.size <= PREVIEW_URL_LIMIT) break;
    if (visible.has(id)) continue;
    const url = urls.get(id);
    if (url) URL.revokeObjectURL(url);
    urls.delete(id);
    attempted.delete(id);
    removed = true;
  }
  return removed;
}

const DESKTOP_QUERY = "(min-width: 721px)";
/** Height of the controls stacked over the top of the map. */
const MAP_TOP_INSET = 112;

function useMediaQuery(query: string) {
  const [matches, setMatches] = useState(() => window.matchMedia(query).matches);
  useEffect(() => {
    const media = window.matchMedia(query);
    const update = () => setMatches(media.matches);
    media.addEventListener("change", update);
    return () => media.removeEventListener("change", update);
  }, [query]);
  return matches;
}

function hasUsableCoordinates(event: Pick<LifeEvent, "latitude" | "longitude">): event is Pick<LifeEvent, "latitude" | "longitude"> & { latitude: number; longitude: number } {
  return typeof event.latitude === "number" && Number.isFinite(event.latitude) && event.latitude >= -90 && event.latitude <= 90
    && typeof event.longitude === "number" && Number.isFinite(event.longitude) && event.longitude >= -180 && event.longitude <= 180
    && !(event.latitude === 0 && event.longitude === 0);
}

function coordinates(event: { latitude?: number; longitude?: number }) {
  return hasUsableCoordinates(event) ? `${event.latitude.toFixed(5)}, ${event.longitude.toFixed(5)}` : t("位置情報なし");
}

/** The place the user named at [coordinate]: the nearest anchor whose radius reaches it. */
function namedPlaceAt(places: Place[], coordinate: { latitude: number; longitude: number }): Place | undefined {
  return matchPlace(places, coordinate)?.place;
}

/** How far a named place reaches, for the history sheet. */
function placeReach(place: Place) {
  const extra = place.anchors?.length ?? 0;
  return t("半径{0}m{1}", place.radiusMeters ?? DEFAULT_PLACE_RADIUS_METERS, extra ? t(" · ほか{0}地点", extra) : "");
}

const CORRECTION_LABELS: Record<TimelineCorrectionKind, string> = {
  exclude: "測位を除外",
  join_stay: "滞在をつなげる",
  not_stay: "滞在ではない",
};

const timeOf = (milliseconds: number) => formatTime(new Date(milliseconds));

/** 1, 2, 3… for the day's stays in time order: the timeline and the map show the same number. */
function numberStays(stays: { id: string; startedAt: string }[]) {
  return new Map([...stays].sort((a, b) => a.startedAt.localeCompare(b.startedAt)).map((stay, index) => [stay.id, index + 1]));
}

/** Closer than this, two stays' circles overlap on the map and their numbers would stack. */
const STAY_LABEL_MERGE_METERS = 40;

/** Stays in time order, grouped with the earlier stays whose centre is within `meters`. */
function groupNearbyStays<T extends { startedAt: string; latitude: number; longitude: number }>(stays: T[], meters: number) {
  const groups: T[][] = [];
  for (const stay of [...stays].sort((a, b) => a.startedAt.localeCompare(b.startedAt))) {
    const group = groups.find(([first]) => distanceMeters(first, stay) < meters);
    if (group) group.push(stay);
    else groups.push([stay]);
  }
  return groups;
}

/** A number drawn at the centre of a stay or place circle. It does not take clicks, so the circle still does. */
function numberMarker(point: L.LatLngExpression, value: number | string, opacity: number, html?: string) {
  const text = String(value);
  const width = Math.max(22, 10 + text.length * 7);
  // `html` is built only from numbers, so it needs no escaping.
  const icon = L.divIcon({ className: "map-number", html: html ?? escapeHtml(text), iconSize: [width, 22], iconAnchor: [width / 2, 11] });
  return L.marker(point, { icon, interactive: false, keyboard: false, opacity, zIndexOffset: 200 });
}

/** A place's name, or its coordinate when it has none. */
function placeLabel(places: Place[], coordinate: { latitude: number; longitude: number }) {
  return namedPlaceAt(places, coordinate)?.name ?? coordinates(coordinate);
}

function eventMediaSummary(event: Pick<LifeEvent, "mediaType" | "photoCount">) {
  return event.mediaType === "video" ? t("動画 {0}本", event.photoCount) : t("写真 {0}枚", event.photoCount);
}

function mediaSummaryOf(events: LifeEvent[]) {
  return mediaSummary(
    events.filter((event) => event.mediaType !== "video").reduce((sum, event) => sum + event.photoCount, 0),
    events.filter((event) => event.mediaType === "video").reduce((sum, event) => sum + event.photoCount, 0),
  );
}

function escapeHtml(value: string) {
  return value.replace(/[&<>'"]/g, (character) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", "'": "&#39;", "\"": "&quot;" })[character] ?? character);
}

// ---- Authentication -------------------------------------------------------

function AuthScreen({ onClose }: { onClose: () => void }) {
  const [signUp, setSignUp] = useState(false);
  const [email, setEmail] = useState("");
  const [password, setPassword] = useState("");
  const [message, setMessage] = useState<string>();
  const [notice, setNotice] = useState<string>();
  const [isSubmitting, setIsSubmitting] = useState(false);
  const [showPassword, setShowPassword] = useState(false);
  const modalRef = useModalFocus<HTMLDivElement>();
  useEscape(onClose);

  async function submit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    setIsSubmitting(true);
    setMessage(undefined);
    setNotice(undefined);
    try {
      const result = signUp
        ? await authClient.signUp.email({ email, password, name: email.split("@")[0] || "Remo user" })
        : await authClient.signIn.email({ email, password });
      if (result.error) {
        // The server may require a confirmed address before the first sign-in.
        setMessage(result.error.code === "EMAIL_NOT_VERIFIED"
          ? t("メールアドレスの確認が必要です。届いた確認メールのリンクを開いてから、もう一度ログインしてください。")
          : result.error.status === 429 ? t("試行回数が多すぎます。しばらくしてから再度お試しください。")
          : result.error.message ?? t("認証に失敗しました。"));
      } else if (signUp && !(result.data as { token?: string | null } | null)?.token) {
        setSignUp(false);
        setNotice(t("確認メールを送信しました。メール内のリンクを開いてからログインしてください。"));
      }
    } catch {
      setMessage(t("接続できませんでした。通信環境を確認してください。"));
    } finally {
      setIsSubmitting(false);
    }
  }

  function selectMode(next: boolean) {
    setSignUp(next);
    setMessage(undefined);
  }

  return <div ref={modalRef} data-modal tabIndex={-1} className="auth-screen" role="dialog" aria-modal="true" aria-label={t("ログイン")}>
    <div className="auth-column">
      <div className="auth-top"><IconButton icon="close" label={t("閉じる")} onClick={onClose}/></div>
      <div className="auth-brand"><span className="auth-brand-mark"><AppMark size={30}/></span><span>remo</span></div>
      <h1>{t("毎日を、静かに。")}<br/>{t("自分のために。")}</h1>
      <p className="auth-lead">{t("位置と写真を1日の地図にまとめて、あとから眺められます。ログインすると記録がバックアップされ、Webや他の端末でも見られます。")}</p>
      <form className="auth-card" onSubmit={(event) => void submit(event)}>
        <SegmentedControl label={t("認証モード")} value={signUp ? "signup" : "login"} options={[
          { value: "login", label: t("ログイン") },
          { value: "signup", label: t("新規登録") },
        ]} onChange={(next) => selectMode(next === "signup")}/>
        <div className="auth-heading">
          <h2>{signUp ? t("はじめましょう") : t("おかえりなさい")}</h2>
          <p>{signUp ? t("メールアドレスとパスワードで登録します。") : t("登録したメールアドレスでログインします。")}</p>
        </div>
        <TextField className="rounded" label={t("メールアドレス")} leading="email" type="email" autoComplete={signUp ? "username" : "email"} value={email} onChange={(event) => setEmail(event.target.value)} required/>
        <TextField
          className="rounded"
          label={t("パスワード")}
          leading="lock"
          type={showPassword ? "text" : "password"}
          autoComplete={signUp ? "new-password" : "current-password"}
          minLength={8}
          value={password}
          onChange={(event) => setPassword(event.target.value)}
          supporting={signUp ? t("8文字以上") : undefined}
          required
          trailing={<IconButton icon={showPassword ? "visibilityOff" : "visibility"} label={showPassword ? t("パスワードを隠す") : t("パスワードを表示")} onClick={() => setShowPassword((value) => !value)}/>}
        />
        {notice && <p className="notice-container" role="status"><Icon name="email" size={20}/><span>{notice}</span></p>}
        {message && <p className="error-container" role="alert"><Icon name="errorOutline" size={20}/><span>{message}</span></p>}
        <button className="filled-button wide" disabled={isSubmitting}>{isSubmitting ? <Spinner size={20} light/> : signUp ? t("アカウントを作成") : t("ログイン")}</button>
      </form>
      <button type="button" className="text-button auth-skip" onClick={onClose}>{t("ログインせずに使う")}</button>
    </div>
  </div>;
}

// ---- Map ------------------------------------------------------------------

type MapCoordinate = { latitude: number; longitude: number };
type MapFocus = MapCoordinate & {
  activityId: string;
  kind: "movement" | "stay";
  path: [number, number][];
};
type CurrentLocation = MapCoordinate & { accuracyMeters?: number };
/** Parts of the map covered by overlays; camera moves keep targets inside the rest. */
type MapInsets = { top: number; right: number; bottom: number; left: number };

function mapFocus(activity: TimelineActivity): MapFocus {
  return activity.kind === "stay"
    ? { activityId: activity.id, kind: "stay", latitude: activity.latitude, longitude: activity.longitude, path: [[activity.latitude, activity.longitude]] }
    : { activityId: activity.id, kind: "movement", latitude: activity.to[0], longitude: activity.to[1], path: activity.path };
}

/** Centers [target] inside the visible (uncovered) part of the map. */
function centerInView(map: L.Map, target: L.LatLngExpression, zoom: number, insets: MapInsets, animate: boolean) {
  const offset = L.point((insets.left - insets.right) / 2, (insets.top - insets.bottom) / 2);
  const center = map.unproject(map.project(target, zoom).subtract(offset), zoom);
  map.setView(center, zoom, { animate: animate && !prefersReducedMotion() });
}

/** Fits every point into the visible area, matching Android's fitMap. */
function fitMap(map: L.Map, points: [number, number][], insets: MapInsets, animate: boolean, fallback?: MapCoordinate) {
  if (!points.length) {
    if (fallback) centerInView(map, [fallback.latitude, fallback.longitude], 16, insets, animate);
    else centerInView(map, DEFAULT_CENTER, 11, insets, animate);
    return;
  }
  const bounds = L.latLngBounds(points);
  const span = Math.max(bounds.getNorth() - bounds.getSouth(), bounds.getEast() - bounds.getWest());
  if (points.length === 1 || span < 0.0005) {
    centerInView(map, bounds.getCenter(), points.length === 1 ? 17 : 18, insets, animate);
    return;
  }
  map.fitBounds(bounds, { paddingTopLeft: [insets.left + 48, insets.top + 48], paddingBottomRight: [insets.right + 48, insets.bottom + 48], maxZoom: 18, animate: animate && !prefersReducedMotion() });
}

function photoMarkerHtml(preview: string | undefined, count: number, isVideo: boolean) {
  const glyph = `<svg viewBox="0 0 24 24" width="18" height="18" fill="currentColor" aria-hidden="true"><path d="${isVideo ? "M17 10.5V7c0-.55-.45-1-1-1H4c-.55 0-1 .45-1 1v10c0 .55.45 1 1 1h12c.55 0 1-.45 1-1v-3.5l4 4v-11l-4 4z" : "M12 15.2a3.2 3.2 0 1 0 0-6.4 3.2 3.2 0 0 0 0 6.4zM9 2 7.17 4H4c-1.1 0-2 .9-2 2v12c0 1.1.9 2 2 2h16c1.1 0 2-.9 2-2V6c0-1.1-.9-2-2-2h-3.17L15 2H9zm3 15c-2.76 0-5-2.24-5-5s2.24-5 5-5 5 2.24 5 5-2.24 5-5 5z"}"/></svg>`;
  const face = preview ? `<img src="${escapeHtml(preview)}" alt="" />` : `<span class="photo-marker-glyph">${glyph}</span>`;
  const badge = count > 1 ? `<b class="photo-marker-count">${count > 99 ? "99+" : count}</b>` : "";
  return `<span class="photo-marker"><span class="photo-marker-ring">${face}</span>${badge}</span>`;
}

/** Screen radius of an all-time place: log-scaled so home does not cover the map. */
function placeMarkerRadius(totalDurationMs: number) {
  const hours = Math.max(0, totalDurationMs) / 3_600_000;
  return Math.min(22, 5 + Math.log2(1 + hours) * 2.2);
}

/** Places visited long ago fade, like the day's route. */
function placeMarkerOpacity(lastVisitedAt: string, now: number) {
  const ageDays = Math.max(0, now - new Date(lastVisitedAt).getTime()) / 86_400_000;
  return Math.max(0.12, 0.55 - Math.log10(1 + ageDays) * 0.15);
}

type SavedView = { center: L.LatLng; zoom: number };

/** Leaflet moves and zooms a focused map with the arrow, + and - keys, without telling anyone. */
const MAP_KEYS_HINT = "矢印キーで地図を動かし、+ と - で拡大・縮小します";
const mapMotion = () => prefersReducedMotion() ? { zoomAnimation: false, fadeAnimation: false, markerZoomAnimation: false, inertia: false } : {};

function LeafletMap({ timeline, previews, viewKey, focus, currentLocation, places, placeNames, selectedPlaceId, getInsets, onSelectPhotos, onSelectPlace }: { timeline: TimelineRenderSnapshot; previews: Map<string, string>; viewKey: string; focus?: MapFocus; currentLocation?: CurrentLocation; places?: AllTimeStayPlace[]; placeNames: Place[]; selectedPlaceId?: string; getInsets: () => MapInsets; onSelectPhotos: (photos: LifeEvent[]) => void; onSelectPlace: (place: AllTimeStayPlace) => void }) {
  const mapElementRef = useRef<HTMLDivElement>(null);
  const mapRef = useRef<L.Map | null>(null);
  const layerRef = useRef<L.LayerGroup | null>(null);
  // Photo markers load their previews in batches after the day is drawn; a
  // separate layer keeps each arrival from rebuilding the route and stays.
  const photoLayerRef = useRef<L.LayerGroup | null>(null);
  // Thousands of route segments and stay circles draw far faster on one canvas
  // than as individual SVG path nodes.
  const routeRendererRef = useRef<L.Renderer | null>(null);
  const placeRendererRef = useRef<L.Renderer | null>(null);
  const currentLocationLayerRef = useRef<L.LayerGroup | null>(null);
  const currentLocationMarkerRef = useRef<L.CircleMarker | null>(null);
  const onSelectPhotosRef = useRef(onSelectPhotos);
  const onSelectPlaceRef = useRef(onSelectPlace);
  const focusedViewKeyRef = useRef<string | null>(null);
  // The all-places view keeps its camera while the user visits a day and comes back.
  const allPlacesViewRef = useRef<SavedView | undefined>(undefined);
  const [ready, setReady] = useState(false);
  const { movementSegments, stayClusters, photoClusters, mapNodes } = timeline;
  const allPlaces = places !== undefined;
  // The popups hold texts.
  const language = useLanguage();
  const { route: ROUTE_COLOR, focusRoute: FOCUS_ROUTE_COLOR, stay: STAY_COLOR } = MAP_COLORS[useDarkTheme() ? "dark" : "light"];
  useEffect(() => { onSelectPhotosRef.current = onSelectPhotos; }, [onSelectPhotos]);
  useEffect(() => { onSelectPlaceRef.current = onSelectPlace; }, [onSelectPlace]);
  const isToday = !allPlaces && viewKey === dateKey(new Date());
  const fitPoints = useMemo(() => {
    if (places) return places.map((place) => [place.latitude, place.longitude] as [number, number]);
    return currentLocation && isToday ? [...mapNodes, [currentLocation.latitude, currentLocation.longitude] as [number, number]] : mapNodes;
  }, [currentLocation, isToday, mapNodes, places]);

  useEffect(() => {
    const element = mapElementRef.current;
    if (!element) return;
    const map = L.map(element, { attributionControl: true, zoomControl: false, minZoom: 2, maxZoom: MAP_MAX_ZOOM, worldCopyJump: true, ...mapMotion() }).setView(DEFAULT_CENTER, 11);
    map.attributionControl.setPrefix(false);
    L.tileLayer(TILE_URL, { maxZoom: MAP_MAX_ZOOM, attribution: TILE_ATTRIBUTION }).addTo(map);
    mapRef.current = map;
    layerRef.current = L.layerGroup().addTo(map);
    photoLayerRef.current = L.layerGroup().addTo(map);
    routeRendererRef.current = L.canvas({ padding: 0.5 });
    // Hundreds of place circles draw far faster on one canvas than as SVG nodes.
    placeRendererRef.current = L.canvas({ padding: 0.5 });
    currentLocationLayerRef.current = L.layerGroup().addTo(map);
    map.on("moveend", () => {
      if (focusedViewKeyRef.current === "all:ready") allPlacesViewRef.current = { center: map.getCenter(), zoom: map.getZoom() };
    });
    setReady(true);
    return () => { map.remove(); mapRef.current = null; layerRef.current = null; photoLayerRef.current = null; routeRendererRef.current = null; placeRendererRef.current = null; currentLocationLayerRef.current = null; currentLocationMarkerRef.current = null; };
  }, []);

  useEffect(() => {
    const layer = layerRef.current;
    if (!ready || !layer || !places) return;
    layer.clearLayers();
    const now = Date.now();
    const renderer = placeRendererRef.current ?? undefined;
    // Smaller circles last so a frequent place never hides a rare one nearby.
    [...places].sort((first, second) => second.totalDurationMs - first.totalDurationMs).forEach((place) => {
      const selected = place.id === selectedPlaceId;
      const opacity = placeMarkerOpacity(place.lastVisitedAt, now);
      const marker = L.circleMarker([place.latitude, place.longitude], {
        renderer,
        radius: placeMarkerRadius(place.totalDurationMs) + (selected ? 3 : 0),
        color: selected ? "#ffffff" : STAY_COLOR,
        weight: selected ? 3 : 1,
        opacity: selected ? 1 : Math.min(1, opacity + 0.3),
        fillColor: STAY_COLOR,
        fillOpacity: selected ? 0.9 : opacity,
      }).addTo(layer);
      marker.on("click", () => onSelectPlaceRef.current(place));
    });
    // The list numbers its places in this order; label the ones it shows first.
    places.slice(0, PLACE_LIST_PAGE).forEach((place, index) => {
      numberMarker([place.latitude, place.longitude], index + 1, place.id === selectedPlaceId ? 1 : 0.85).addTo(layer);
    });
  }, [STAY_COLOR, places, ready, selectedPlaceId]);

  useEffect(() => {
    const layer = layerRef.current;
    if (!ready || !layer || allPlaces) return;
    let openPopupKey: string | undefined;
    layer.eachLayer((item) => {
      if (item.isPopupOpen()) openPopupKey = (item as L.Layer & { remoPopupKey?: string }).remoPopupKey;
    });
    layer.clearLayers();
    let popupToRestore: L.Layer | undefined;
    const stayNumbers = numberStays(stayClusters);
    const dimmed = Boolean(focus);
    const renderer = routeRendererRef.current ?? undefined;
    movementSegments.forEach((segment) => {
      // Nothing was recorded along this segment: it only connects two known points.
      const untracked = segment.gapMs >= UNTRACKED_GAP_MS;
      // Deepens in shade as well as opacity toward the end of the day, so the line shows its direction.
      L.polyline([segment.from, segment.to], { renderer, color: mixColor(ROUTE_COLOR, FOCUS_ROUTE_COLOR, segment.opacity), weight: untracked ? 2 : 4, dashArray: untracked ? "2 8" : undefined, opacity: dimmed ? segment.opacity * 0.2 : segment.opacity, lineCap: "round", lineJoin: "round", interactive: false }).addTo(layer);
    });
    stayClusters.forEach((stay) => {
      const selected = focus?.kind === "stay" && focus.activityId === stay.id;
      const circle = L.circle([stay.latitude, stay.longitude], {
        renderer,
        radius: stayCircleRadiusMeters(stay.durationMs) + (selected ? 8 : 0),
        color: STAY_COLOR,
        weight: selected ? 2.5 : 1.5,
        opacity: !focus ? 0.67 : selected ? 1 : 0.2,
        fillColor: STAY_COLOR,
        fillOpacity: !focus ? 0.18 : selected ? 0.35 : 0.055,
      }).addTo(layer);
      const popupKey = `stay:${stay.events[0]?.event.id ?? stay.id}`;
      (circle as L.Circle & { remoPopupKey?: string }).remoPopupKey = popupKey;
      circle.bindPopup(`<div class="map-popup"><strong>${escapeHtml(namedPlaceAt(placeNames, stay)?.name ?? t("滞在"))}</strong><span>${escapeHtml(formatTime(stay.startedAt))} – ${escapeHtml(formatTime(stay.endedAt))} · ${escapeHtml(elapsedStayLabel(stay.durationMs))}</span></div>`, { className: "remo-popup", closeButton: false });
      if (openPopupKey === popupKey) popupToRestore = circle;
    });
    // Stays at the same spot share one label ("1·6"), so their numbers never stack.
    groupNearbyStays(stayClusters, STAY_LABEL_MERGE_METERS).forEach((group) => {
      const focusedId = focus?.kind === "stay" ? focus.activityId : undefined;
      const selected = group.some((stay) => stay.id === focusedId);
      const numbered = group.filter((stay) => stayNumbers.has(stay.id));
      if (!numbered.length) return;
      // In a shared label the focused stay stays bright and the others fade.
      const parts = numbered.map((stay) => selected && stay.id !== focusedId ? `<span class="other">${stayNumbers.get(stay.id)}</span>` : String(stayNumbers.get(stay.id)));
      const text = numbered.map((stay) => stayNumbers.get(stay.id)).join("·");
      numberMarker([group[0].latitude, group[0].longitude], text, !focus || selected ? 1 : 0.3, parts.join("·")).addTo(layer);
    });
    if (focus?.kind === "movement" && focus.path.length > 1) {
      L.polyline(focus.path, { renderer, color: FOCUS_ROUTE_COLOR, weight: 6, opacity: 1, lineCap: "round", lineJoin: "round", interactive: false }).addTo(layer);
    }
    popupToRestore?.openPopup();
  }, [FOCUS_ROUTE_COLOR, ROUTE_COLOR, STAY_COLOR, allPlaces, focus, language, movementSegments, placeNames, ready, stayClusters]);

  // Previews arrive a few at a time; only the photo markers depend on them.
  useEffect(() => {
    const layer = photoLayerRef.current;
    if (!ready || !layer) return;
    // The markers are drawn again whenever a preview arrives; the focus stays on the same photos.
    const focusedPhoto = document.activeElement instanceof HTMLElement ? document.activeElement.dataset.photo : undefined;
    layer.clearLayers();
    if (allPlaces) return;
    const dimmed = Boolean(focus);
    photoClusters.forEach((cluster: PhotoCluster) => {
      const first = cluster.events[0];
      const icon = L.divIcon({ className: "remo-photo-marker", html: photoMarkerHtml(previews.get(first?.id), cluster.photoCount + cluster.videoCount, first?.mediaType === "video"), iconSize: [48, 48], iconAnchor: [24, 24] });
      const summary = mediaSummary(cluster.photoCount, cluster.videoCount);
      const marker = L.marker([cluster.latitude, cluster.longitude], { icon, title: summary, zIndexOffset: 300, opacity: dimmed ? 0.4 : 1 }).addTo(layer);
      const open = () => onSelectPhotosRef.current(cluster.events);
      marker.on("click", open);
      const element = marker.getElement();
      if (!element || !first) return;
      element.setAttribute("aria-label", `${formatTime(first.startedAt)} ${summary}`);
      element.dataset.photo = first.id;
      // Leaflet makes the marker a button but only answers to the pointer.
      element.addEventListener("keydown", (event) => {
        if (event.key !== "Enter" && event.key !== " ") return;
        event.preventDefault();
        event.stopPropagation();
        open();
      });
      if (focusedPhoto === first.id) element.focus({ preventScroll: true });
    });
  }, [allPlaces, focus, language, photoClusters, previews, ready]);

  // Current location changes frequently while capturing. Keep it in its own
  // layer so a new GPS sample does not rebuild every route/photo/stay layer.
  useEffect(() => {
    const layer = currentLocationLayerRef.current;
    if (!ready || !layer) return;
    if (!currentLocation) {
      currentLocationMarkerRef.current?.remove();
      currentLocationMarkerRef.current = null;
      return;
    }
    const point: L.LatLngExpression = [currentLocation.latitude, currentLocation.longitude];
    const marker = currentLocationMarkerRef.current ?? L.circleMarker(point, { radius: 8, color: "#ffffff", weight: 3, fillColor: "#1a73e8", fillOpacity: 1, className: "current-location-marker" }).addTo(layer);
    marker.setLatLng(point);
    marker.bindPopup(`<div class="map-popup"><strong>${t("現在地")}</strong><span>${escapeHtml(coordinates(currentLocation))}</span></div>`, { className: "remo-popup", closeButton: false });
    currentLocationMarkerRef.current = marker;
  }, [currentLocation, language, ready]);

  useEffect(() => {
    const map = mapRef.current;
    if (!ready || !map) return;
    if (places) {
      // Keep the current camera until the places are known, then fit them once.
      if (!places.length || focusedViewKeyRef.current === "all:ready") return;
      focusedViewKeyRef.current = "all:ready";
      map.invalidateSize();
      const saved = allPlacesViewRef.current;
      if (saved) map.setView(saved.center, saved.zoom, { animate: false });
      else fitMap(map, fitPoints, getInsets(), false);
      return;
    }
    const focusKey = `${viewKey}:${isToday && currentLocation ? "current" : "timeline"}`;
    if (focusedViewKeyRef.current === focusKey) return;
    // Mark the day first: fitting fires moveend, which must not overwrite the saved all-places view.
    focusedViewKeyRef.current = focusKey;
    map.invalidateSize();
    fitMap(map, fitPoints, getInsets(), false, currentLocation);
  }, [currentLocation, fitPoints, getInsets, isToday, places, ready, viewKey]);

  useEffect(() => {
    const map = mapRef.current;
    const place = places?.find((candidate) => candidate.id === selectedPlaceId);
    if (!ready || !map || !place) return;
    centerInView(map, [place.latitude, place.longitude], Math.max(map.getZoom(), 15), getInsets(), true);
    // Only a newly selected place moves the camera, not a refreshed place list.
  }, [getInsets, ready, selectedPlaceId]);

  useEffect(() => {
    const map = mapRef.current;
    if (!ready || !map || !focus || allPlaces) return;
    const insets = getInsets();
    if (focus.path.length > 1) {
      map.fitBounds(L.latLngBounds(focus.path), { paddingTopLeft: [insets.left + 40, insets.top + 40], paddingBottomRight: [insets.right + 40, insets.bottom + 40], maxZoom: 18, animate: !prefersReducedMotion() });
    } else {
      centerInView(map, [focus.latitude, focus.longitude], Math.max(map.getZoom(), 16), insets, true);
    }
  }, [allPlaces, focus, getInsets, ready]);

  return <div className="leaflet-map-shell">
    <div id="map" className="leaflet-map" ref={mapElementRef} role="application" aria-label={allPlaces ? t("これまでに滞在した場所の地図") : t("位置情報と写真の地図")} aria-description={t(MAP_KEYS_HINT)}/>
    <div className="map-controls map-controls-end">
      {currentLocation && <MapControlButton icon="myLocation" label={t("現在地を表示")} onClick={() => { const map = mapRef.current; if (map) centerInView(map, [currentLocation.latitude, currentLocation.longitude], 16, getInsets(), true); }}/>}
      <MapControlButton icon="zoomOutMap" label={allPlaces ? t("すべての滞在場所を表示") : t("この日の記録全体を表示")} disabled={!fitPoints.length} onClick={() => { const map = mapRef.current; if (map) fitMap(map, fitPoints, getInsets(), true); }}/>
    </div>
  </div>;
}

/** 48px floating control drawn on top of the map. */
function MapControlButton({ id, icon, label, disabled, onClick }: { id?: string; icon: IconName; label: string; disabled?: boolean; onClick: () => void }) {
  return <button id={id} type="button" className="map-control-button" onClick={onClick} disabled={disabled} aria-label={label} title={label}><Icon name={icon}/></button>;
}

function RecordingPill({ recording, issue, onClick }: { recording: boolean; issue?: string; onClick: () => void }) {
  return <button type="button" className="recording-pill" onClick={onClick} aria-label={issue ?? (recording ? t("記録中") : t("記録を停止中"))} title={issue}><i className={issue ? "warn" : recording ? "live" : ""}/>{issue ?? (recording ? t("記録中") : t("記録を停止中"))}</button>;
}

// ---- Timeline sheet -------------------------------------------------------

const EARLIEST_DATE = "1900-01-01";

// :focus-visible matches a date input however it got the focus, so the app
// keeps track of what was used last.
let keyboardUsedLast = false;
if (typeof window !== "undefined") {
  window.addEventListener("keydown", () => { keyboardUsedLast = true; }, true);
  window.addEventListener("pointerdown", () => { keyboardUsedLast = false; }, true);
}

/**
 * The native date input, laid over a formatted date. A pointer or touch only
 * opens the picker and the formatted date stays on screen; keyboard focus
 * reveals the input so a date can be typed.
 */
function DateInput({ label, value, onChange }: { label: string; value: string; onChange: (value: string) => void }) {
  // What is in the input, which differs from the chosen date while one is typed.
  const [draft, setDraft] = useState(value);
  useEffect(() => setDraft(value), [value]);
  const today = dateKey(new Date());
  return <input type="date" className="date-input" aria-label={label} value={draft} min={EARLIEST_DATE} max={today}
    onChange={(event) => {
      const next = event.target.value;
      setDraft(next);
      // A year typed digit by digit passes through 0002, 0020 and 0202.
      if (next >= EARLIEST_DATE && next <= today) onChange(next);
    }}
    onFocus={(event) => { if (keyboardUsedLast) event.currentTarget.dataset.keyboard = ""; }}
    onKeyDown={(event) => { event.currentTarget.dataset.keyboard = ""; }}
    onPointerDown={(event) => { delete event.currentTarget.dataset.keyboard; }}
    onClick={(event) => {
      const input = event.currentTarget;
      // Without showPicker the input has to be seen to be used.
      try { input.showPicker(); } catch { input.dataset.keyboard = ""; }
    }}
    onBlur={(event) => { delete event.currentTarget.dataset.keyboard; setDraft(value); }}/>;
}

function DayHeader({ selectedDate, onDateChange }: { selectedDate: string; onDateChange: (value: string) => void }) {
  const today = dateKey(new Date());
  const isToday = selectedDate >= today;
  const yesterday = (() => { const date = dayDate(today); date.setDate(date.getDate() - 1); return dateKey(date); })();
  const relative = selectedDate === today ? t("今日") : selectedDate === yesterday ? t("昨日") : undefined;
  return <div className="day-header">
    <div className="day-title date-control">
      <span><strong role="heading" aria-level={2}>{formatDayTitle(dayDate(selectedDate))}</strong><small>{[t("{0}年", selectedDate.slice(0, 4)), relative].filter(Boolean).join(" · ")}</small></span>
      <Icon name="expandMore" size={20}/>
      <DateInput label={t("日付を選択")} value={selectedDate} onChange={onDateChange}/>
    </div>
    {!isToday && <button type="button" className="text-button" onClick={() => onDateChange(today)}>{t("今日")}</button>}
    <IconButton icon="chevronLeft" label={t("前の日")} onClick={() => onDateChange(shiftDay(selectedDate, -1))}/>
    <IconButton icon="chevronRight" label={t("次の日")} onClick={() => onDateChange(shiftDay(selectedDate, 1))} disabled={isToday}/>
  </div>;
}

/** A drag this far sideways turns the week instead of picking a day. */
const WEEK_SWIPE_PX = 40;

/** The week around the selected day, with a dot under each day that has a record. */
function WeekStrip({ storageId, revision, selectedDate, onDateChange }: { storageId: string; /** Changes whenever stored records do. */ revision: number; selectedDate: string; onDateChange: (value: string) => void }) {
  const today = dateKey(new Date());
  // Any day of the week on screen; it leaves the selected day while browsing.
  const [shownDay, setShownDay] = useState(selectedDate);
  useEffect(() => { setShownDay(selectedDate); setKeyDay(undefined); }, [selectedDate]);
  const days = weekDays(shownDay);
  const [first, last] = [days[0], days[6]];
  const [recorded, setRecorded] = useState<ReadonlySet<string>>(new Set());
  useEffect(() => {
    let cancelled = false;
    listRecordedDays(storageId, { from: dayRange(first).from, to: dayRange(last).to })
      .then((found) => { if (!cancelled) setRecorded(new Set(found)); })
      // Unreadable storage is already reported by the day itself.
      .catch(() => undefined);
    return () => { cancelled = true; };
  }, [first, last, revision, storageId]);
  const canGoNext = last < today;
  const canPick = (day: string) => day <= today && day >= EARLIEST_DATE;
  const turn = (weeks: number) => {
    if (weeks > 0 && !canGoNext) return;
    const next = shiftDay(shownDay, weeks * 7);
    setShownDay(next);
    const shown = weekDays(next);
    announce(`${formatDayTitle(dayDate(shown[0]))} – ${formatDayTitle(dayDate(shown[6]))}`);
  };
  // Tab reaches one day; the arrow keys move between them, also into another week.
  const daysRef = useRef<HTMLDivElement>(null);
  const tabStop = days.includes(selectedDate) && canPick(selectedDate) ? selectedDate : days.filter(canPick).at(-1);
  const [keyDay, setKeyDay] = useState<string>();
  useEffect(() => {
    if (keyDay) daysRef.current?.querySelector<HTMLElement>(`[data-day="${keyDay}"]`)?.focus();
  }, [keyDay]);
  const onDayKey = (event: KeyboardEvent<HTMLButtonElement>, day: string) => {
    if (event.altKey || event.ctrlKey || event.metaKey) return;
    const target = dayForKey(event.key, day);
    if (!target) return;
    event.preventDefault();
    const next = target > today ? today : target < EARLIEST_DATE ? EARLIEST_DATE : target;
    if (!days.includes(next)) setShownDay(next);
    setKeyDay(next);
  };
  const dragRef = useRef<{ x: number; y: number } | undefined>(undefined);
  const swipedRef = useRef(false);
  return <div className="week-strip">
    <button type="button" className="week-turn" aria-label={t("前の週")} onClick={() => turn(-1)}><Icon name="chevronLeft" size={20}/></button>
    <div ref={daysRef} className="week-days" role="toolbar" aria-label={t("週")}
      onPointerDown={(event) => { dragRef.current = { x: event.clientX, y: event.clientY }; swipedRef.current = false; }}
      onPointerCancel={() => { dragRef.current = undefined; }}
      onPointerUp={(event) => {
        const start = dragRef.current;
        dragRef.current = undefined;
        if (!start) return;
        const dx = event.clientX - start.x;
        if (Math.abs(dx) < WEEK_SWIPE_PX || Math.abs(dx) < Math.abs(event.clientY - start.y)) return;
        swipedRef.current = true;
        turn(dx > 0 ? -1 : 1);
      }}
      // A swipe that ends on the day it started on is not a tap on that day.
      onClickCapture={(event) => { if (swipedRef.current) { swipedRef.current = false; event.stopPropagation(); } }}
    >{days.map((day, index) => <button type="button" key={day} data-day={day} className="week-day" disabled={!canPick(day)} tabIndex={day === (keyDay && days.includes(keyDay) ? keyDay : tabStop) ? 0 : -1} onKeyDown={(event) => onDayKey(event, day)} aria-pressed={day === selectedDate} aria-current={day === today ? "date" : undefined} aria-label={`${formatDayTitle(dayDate(day))}${recorded.has(day) ? t("、記録あり") : ""}`} onClick={() => onDateChange(day)}>
      <small>{weekdayLabel(index)}</small>
      <span>{Number(day.slice(8))}</span>
      <i className={recorded.has(day) ? "recorded" : undefined}/>
    </button>)}</div>
    <button type="button" className="week-turn" aria-label={t("次の週")} disabled={!canGoNext} onClick={() => turn(1)}><Icon name="chevronRight" size={20}/></button>
  </div>;
}

/** `label` is read instead of `text` when the icon carries the meaning, as for the photo count. */
function SummaryChip({ icon, tone, text, label }: { icon: IconName; tone: string; text: string; label?: string }) {
  return <span className="summary-chip"><Icon name={icon} size={16} className={`tint-${tone}`}/>{label ? <><span aria-hidden="true">{text}</span><span className="sr-only">{label}</span></> : text}</span>;
}

function PhotoThumb({ event, preview, overlay, onClick, large = false }: { event: LifeEvent; preview?: string; overlay?: string; onClick: () => void; large?: boolean }) {
  const isVideo = event.mediaType === "video";
  // A stored preview can be the original file when the browser cannot decode
  // it (HEIC, some video codecs). Fall back to the kind's glyph instead of a
  // blank tile; a later preview URL gets a fresh chance.
  const [failed, setFailed] = useState(false);
  useEffect(() => setFailed(false), [preview]);
  const showImage = Boolean(preview) && !failed;
  return <button type="button" className={`photo-thumb${large ? " large" : ""}`} onClick={(click) => { click.stopPropagation(); onClick(); }} aria-label={`${formatTime(event.startedAt)} ${eventMediaSummary(event)}`}>
    {showImage ? <img src={preview} alt="" loading="lazy" decoding="async" onError={() => setFailed(true)}/> : <Icon name={isVideo ? "videocam" : "photoCamera"} size={large ? 24 : 20} className="photo-thumb-glyph"/>}
    {isVideo && <Icon name="playCircle" size={16} className="photo-thumb-video"/>}
    {overlay && <span className="photo-thumb-overlay">{overlay}</span>}
  </button>;
}

function PhotoStrip({ entries, previews, onOpen }: { entries: LifeEvent[]; previews: Map<string, string>; onOpen: () => void }) {
  const visible = entries.slice(0, 4);
  const hidden = entries.slice(visible.length).reduce((sum, entry) => sum + entry.photoCount, 0);
  return <div className="photo-strip">{visible.map((entry, index) => <PhotoThumb key={entry.id} event={entry} preview={previews.get(entry.id)} overlay={index === visible.length - 1 && hidden > 0 ? `+${hidden}` : undefined} onClick={onOpen}/>)}</div>;
}

/** A stay's photos as one wide picture and their count. Without any image to show, the small tiles say what there is. */
function StayCover({ entries, previews, onOpen }: { entries: LifeEvent[]; previews: Map<string, string>; onOpen: () => void }) {
  // Previews the browser could not decode; the next entry takes their place.
  const [failed, setFailed] = useState<ReadonlySet<string>>(new Set());
  const cover = coverEntry(entries, (entry) => { const url = previews.get(entry.id); return url !== undefined && !failed.has(url); });
  if (!cover) return <PhotoStrip entries={entries} previews={previews} onOpen={onOpen}/>;
  const url = previews.get(cover.id)!;
  const count = entries.reduce((sum, entry) => sum + entry.photoCount, 0);
  const summary = mediaSummaryOf(entries);
  return <button type="button" className="stay-cover" onClick={onOpen} aria-label={summary}>
    <img src={url} alt="" loading="lazy" decoding="async" onError={() => setFailed((current) => new Set(current).add(url))}/>
    {cover.mediaType === "video" && <Icon name="playCircle" size={32} className="stay-cover-video"/>}
    {count > 1 && <span className="stay-cover-count">{entries.some((entry) => entry.mediaType === "video") ? summary : t("{0}枚", count)}</span>}
  </button>;
}

/** Row geometry shared by every timeline entry so the rail stays continuous. */
function TimelineRow({ startedAt, endedAt, isFirst, isLast, badge, children }: { startedAt: string; endedAt?: string; isFirst: boolean; isLast: boolean; badge: ReactNode; children: ReactNode }) {
  return <li className={`timeline-row${isFirst ? " first" : ""}${isLast ? " last" : ""}`}>
    <time className="timeline-row-time" dateTime={startedAt} aria-hidden="true"><span>{formatTime(startedAt)}</span>{endedAt && <small>{formatTime(endedAt)}</small>}</time>
    <span className="timeline-row-badge">{badge}</span>
    <div className="timeline-row-content">{children}</div>
  </li>;
}

function RowTitle({ title, trailing }: { title: string; trailing?: string }) {
  return <span className="row-title"><strong>{title}</strong>{trailing && <span>{trailing}</span>}</span>;
}

function ActivityRow({ activity, stayNumber, placeName, isFirst, isLast, selected, previews, onFocus, onSelectPhotos, onNamePlace, onOpenHistory, onJoinPrevious, onNotStay }: { activity: TimelineActivity; /** The stay's number on the map. */ stayNumber?: number; placeName?: string; isFirst: boolean; isLast: boolean; selected: boolean; previews: Map<string, string>; onFocus: () => void; onSelectPhotos: (photos: LifeEvent[]) => void; /** Names the place of an unnamed stay. */ onNamePlace: () => void; onOpenHistory: () => void; /** Present when an earlier stay of the day can be joined to this one. */ onJoinPrevious?: () => void; onNotStay: () => void }) {
  const stay = activity.kind === "stay";
  return <TimelineRow startedAt={activity.startedAt} endedAt={activity.endedAt} isFirst={isFirst} isLast={isLast} badge={stay ? stayNumber ? <NumberBadge value={stayNumber}/> : <IconBadge name="place" tone="green"/> : <IconBadge name="route" tone="teal"/>}>
    {/* The row select is its own button; the photo strip and the actions are
        siblings because a button may not contain them. CSS stretches the
        button over the card so a click anywhere on it still selects. */}
    <div className={`row-card ${activity.kind}${selected ? " selected" : ""}`}>
      <button type="button" className="row-card-select" aria-pressed={selected} onClick={onFocus}>
        {/* The rail's times are outside the button, so they are hidden there and said here. */}
        <span className="sr-only">{`${stayNumber ? `${stayNumber} ` : ""}${formatTime(activity.startedAt)}〜${formatTime(activity.endedAt)} `}</span>
        <RowTitle title={stay ? placeName ?? t("滞在") : isMostlyUntracked(activity) ? t("記録なし") : t("移動")} trailing={activityDurationLabel(activity.durationMs)}/>
        {!stay && <span className="row-subtitle">{isMostlyUntracked(activity)
          ? t("直線距離 {0}", formatDistance(activity.distanceMeters))
          : activity.untrackedMs > 0 ? t("{0}・うち記録なし {1}", formatDistance(activity.distanceMeters), activityDurationLabel(activity.untrackedMs)) : formatDistance(activity.distanceMeters)}</span>}
      </button>
      {activity.photos.length > 0 && (stay
        ? <StayCover entries={activity.photos} previews={previews} onOpen={() => onSelectPhotos(activity.photos)}/>
        : <PhotoStrip entries={activity.photos} previews={previews} onOpen={() => onSelectPhotos(activity.photos)}/>)}
      {stay && selected && <div className="row-card-actions">
        {!placeName && <button type="button" className="text-button row-card-action" onClick={onNamePlace}><Icon name="edit" size={18}/>{t("名前を付ける")}</button>}
        <button type="button" className="text-button row-card-action" onClick={onOpenHistory}><Icon name="restore" size={18}/>{t("この場所の訪問履歴")}</button>
        {onJoinPrevious && <button type="button" className="text-button row-card-action" onClick={onJoinPrevious}><Icon name="route" size={18}/>{t("前の滞在とつなげる")}</button>}
        <button type="button" className="text-button row-card-action" onClick={onNotStay}><Icon name="eventBusy" size={18}/>{t("滞在ではない")}</button>
      </div>}
    </div>
  </TimelineRow>;
}

/** Sleep from the cloud backup; read-only, so it is not a button. */
function SleepRow({ session, day, isFirst, isLast }: { session: SleepSession; day: string; isFirst: boolean; isLast: boolean }) {
  const startedBefore = sleepStartedBefore(session, day);
  const startedAt = new Date(session.startedAt);
  const endedAt = new Date(session.endedAt);
  // Both times sit in the rail like the phone apps; the subtitle names the bedtime and wake-up.
  return <TimelineRow startedAt={startedAt.toISOString()} endedAt={endedAt.toISOString()} isFirst={isFirst} isLast={isLast} badge={<IconBadge name="bedtime" tone="indigo"/>}>
    <div className="row-card sleep">
      <RowTitle title={t("睡眠")} trailing={activityDurationLabel(session.endedAt - session.startedAt)}/>
      <span className="row-subtitle">{t("{0}{1} 就寝 → {2} 起床", startedBefore ? t("前日 ") : "", formatTime(startedAt), formatTime(endedAt))}</span>
    </div>
  </TimelineRow>;
}

function PhotoGroupRow({ entries, isFirst, isLast, previews, onOpen }: { entries: LifeEvent[]; isFirst: boolean; isLast: boolean; previews: Map<string, string>; onOpen: () => void }) {
  const first = entries[0].startedAt;
  const last = entries.at(-1)!.startedAt;
  return <TimelineRow startedAt={first} endedAt={formatTime(last) !== formatTime(first) ? last : undefined} isFirst={isFirst} isLast={isLast} badge={<IconBadge name="photoCamera" tone="amber"/>}>
    <div className="row-card">
      <button type="button" className="row-card-select" aria-haspopup="dialog" onClick={onOpen}>
        <span className="sr-only">{`${formatTime(first)}${formatTime(last) !== formatTime(first) ? `〜${formatTime(last)}` : ""} `}</span>
        <RowTitle title={mediaSummaryOf(entries)}/>
        {entries.every((entry) => !hasUsableCoordinates(entry)) && <span className="row-subtitle">{t("位置情報なし")}</span>}
      </button>
      <PhotoStrip entries={entries} previews={previews} onOpen={onOpen}/>
    </div>
  </TimelineRow>;
}

function StayPlacesSection({ places, placeNames, onOpenHistory }: { places: StayPlace[]; placeNames: Place[]; onOpenHistory: (place: MapCoordinate) => void }) {
  const [expanded, setExpanded] = useState(false);
  const id = useId();
  const ordered = useMemo(() => [...places].sort((a, b) => b.visitCount - a.visitCount || b.totalDurationMs - a.totalDurationMs), [places]);
  return <section className="stay-places">
    <h3><button type="button" className="stay-places-header" onClick={() => setExpanded((value) => !value)} aria-expanded={expanded}>
      <span><strong>{t("滞在した場所")}</strong><small>{t("{0}か所 · 100m以内の滞在は同じ場所にまとめています", places.length)}</small></span>
      <Icon name={expanded ? "expandLess" : "expandMore"}/>
    </button></h3>
    {expanded && <ul>{ordered.map((place, index) => <li key={place.id}>
      <button type="button" className="stay-place-row" onClick={() => onOpenHistory(place)} aria-haspopup="dialog" aria-label={t("{0}の訪問履歴", placeLabel(placeNames, place))} aria-describedby={`${id}-${index}`}>
        <IconBadge name="place" tone="green"/>
        <div><strong>{placeLabel(placeNames, place)}</strong><small id={`${id}-${index}`}>{t("{0}回 · 合計{1} · {2}", place.visitCount, activityDurationLabel(place.totalDurationMs), place.visits.map((visit: StayCluster) => formatTime(visit.startedAt)).join(" / "))}</small></div>
        <Icon name="chevronRight" className="stay-place-chevron"/>
      </button>
    </li>)}</ul>}
  </section>;
}

/** Fixes that jump off the route, and the corrections laid over the day, with undo. */
function DayCorrectionsSection({ outliers, corrections, onExclude, onUndo }: { outliers: OutlierCandidate[]; corrections: Correction[]; onExclude: () => void; onUndo: (correction: Correction) => void }) {
  const id = useId();
  if (!outliers.length && !corrections.length) return null;
  return <section className="day-corrections">
    {outliers.length > 0 && <div className="day-correction-row outlier">
      <IconBadge name="route" tone="amber"/>
      <div><strong id={`${id}-outliers`}>{t("飛んだ測位 {0}か所", outliers.length)}</strong><small>{t("線から大きく外れてすぐ戻る測位です。除外すると線と滞在から外します（元の記録は残ります）。")}</small></div>
      <button type="button" className="text-button" aria-describedby={`${id}-outliers`} onClick={onExclude}>{t("除外する")}</button>
    </div>}
    {corrections.length > 0 && <>
      <div className="section-label-row"><h3>{t("この日の補正")}</h3><small>{t("{0}件", corrections.length)}</small></div>
      <ul className="day-correction-list">{corrections.map((correction) => <li key={correction.id} className="day-correction-row">
        <div id={`${id}-${correction.id}`}>
          <strong>{t(CORRECTION_LABELS[correction.kind])}{correction.source === "mcp" && <span className="token-badge">AI</span>}</strong>
          <small>{timeOf(correction.startedAt)}{correction.endedAt > correction.startedAt && timeOf(correction.endedAt) !== timeOf(correction.startedAt) ? `–${timeOf(correction.endedAt)}` : ""}</small>
        </div>
        <button type="button" className="text-button" aria-describedby={`${id}-${correction.id}`} onClick={() => onUndo(correction)}>{t("取り消す")}</button>
      </li>)}</ul>
    </>}
  </section>;
}

/** A place a named place can take in: another named place, or a recurring place without a name. */
type MergeCandidate = { id: string; label: string; latitude: number; longitude: number; distanceMeters: number; detail: string; place?: Place };

const MERGE_SEARCH_METERS = 1000;
const PLACE_RADIUS_OPTIONS = [50, 100, 200, 300];

function nearestAnchorDistance(place: Place, point: { latitude: number; longitude: number }) {
  return Math.min(...placeAnchors(place).map((anchor) => distanceMeters(anchor, point)));
}

/** Picks a place to merge into [target]. */
function MergePlaceDialog({ target, candidates, onDismiss, onMerge }: { target: Place; candidates: MergeCandidate[]; onDismiss: () => void; onMerge: (candidate: MergeCandidate) => void }) {
  const full = (target.anchors?.length ?? 0) >= MAX_PLACE_ANCHORS;
  return <Dialog title={t("近くの場所をまとめる")} onDismiss={onDismiss} actions={<button type="button" className="text-button" onClick={onDismiss}>{t("キャンセル")}</button>}>
    <p>{t("選んだ場所の滞在を「{0}」として表示します。名前のある場所を選ぶと、その場所は「{1}」に統合されます。", target.name, target.name)}</p>
    {full ? <p className="dialog-strong">{t("これ以上地点を追加できません（{0}地点まで）。", MAX_PLACE_ANCHORS)}</p>
      : candidates.length === 0 ? <p>{t("1km以内にまとめられる場所はありません。")}</p>
        : <ul className="merge-candidates">{candidates.map((candidate) => <li key={candidate.id}>
          <button type="button" className="stay-place-row" onClick={() => onMerge(candidate)}>
            <IconBadge name="place" tone={candidate.place ? "teal" : "green"}/>
            <div><strong>{candidate.label}</strong><small>{formatDistance(candidate.distanceMeters)} · {candidate.detail}</small></div>
          </button>
        </li>)}</ul>}
  </Dialog>;
}

/** Names a place, renames it, or removes its name. */
function PlaceNameDialog({ current, onDismiss, onSave }: { current?: Place; onDismiss: () => void; onSave: (name: string) => void }) {
  const [name, setName] = useState(current?.name ?? "");
  const trimmed = name.trim();
  return <Dialog title={current ? t("場所の名前を変更") : t("場所に名前を付ける")} onDismiss={onDismiss} actions={<>
    {current && <button type="button" className="text-button danger" onClick={() => onSave("")}>{t("名前を削除")}</button>}
    <button type="button" className="text-button" onClick={onDismiss}>{t("キャンセル")}</button>
    <button type="button" className="text-button" disabled={!trimmed || trimmed === current?.name} onClick={() => onSave(trimmed)}>{t("保存")}</button>
  </>}>
    <p>{t("自宅や職場などの名前を付けると、座標の代わりに表示されます。ログイン中は他の端末にも同期されます。")}</p>
    <form onSubmit={(event) => { event.preventDefault(); if (trimmed && trimmed !== current?.name) onSave(trimmed); }}>
      <TextField label={t("名前")} value={name} maxLength={80} onChange={(event) => setName(event.target.value)}/>
    </form>
  </Dialog>;
}

/** All-time visits to one place, grouped by day. Tapping a day opens it. */
function PlaceHistorySheet({ history, place, placeNames, mergeCandidates, indexError, onRetryIndex, onClose, onOpenDay, onRename, onSavePlace, onMerge }: { history?: StayVisitHistory; place: MapCoordinate; placeNames: Place[]; mergeCandidates: (target: Place) => MergeCandidate[]; /** The stay index could not be read. */ indexError?: boolean; onRetryIndex: () => void; onClose: () => void; onOpenDay: (day: string) => void; onRename: (place: MapCoordinate, current: Place | undefined, name: string) => void; onSavePlace: (place: Place) => void; onMerge: (target: Place, candidate: MergeCandidate) => void }) {
  const days = useMemo(() => {
    const groups: { day: string; visits: StayVisit[] }[] = [];
    history?.visits.forEach((visit) => {
      const day = dateKey(visit.startedAt);
      const last = groups.at(-1);
      if (last?.day === day) last.visits.push(visit);
      else groups.push({ day, visits: [visit] });
    });
    return groups;
  }, [history]);
  const first = history?.visits.at(-1);
  const named = namedPlaceAt(placeNames, place);
  const [naming, setNaming] = useState(false);
  const [merging, setMerging] = useState(false);
  const id = useId();
  const modalRef = useModalFocus<HTMLElement>();
  useEscape(onClose);
  return <div className="scrim sheet-scrim" onMouseDown={(event) => event.target === event.currentTarget && onClose()}>
    <section ref={modalRef} data-modal tabIndex={-1} className="modal-sheet" role="dialog" aria-modal="true" aria-label={named ? t("{0}の訪問履歴", named.name) : t("訪問履歴")}>
      <SheetHandle/>
      <header className="modal-sheet-header">
        <div><h2>{named?.name ?? t("訪問履歴")}</h2><p>{named ? `${coordinates(named)} · ${placeReach(named)}` : t("{0} · 100m以内の滞在", coordinates(place))}</p></div>
        <IconButton icon="edit" label={named ? t("場所の名前を変更") : t("場所に名前を付ける")} onClick={() => setNaming(true)}/>
        <IconButton icon="close" label={t("閉じる")} onClick={onClose}/>
      </header>
      {named && <div className="place-reach">
        <div className="place-reach-row">
          <span>{t("範囲")}</span>
          <SegmentedControl className="segmented compact" label={t("場所の範囲")} value={String(named.radiusMeters ?? DEFAULT_PLACE_RADIUS_METERS)} options={PLACE_RADIUS_OPTIONS.map((radius) => ({ value: String(radius), label: `${radius}m` }))} onChange={(next) => onSavePlace({ ...named, radiusMeters: Number(next), updatedAt: Date.now() })}/>
        </div>
        {(named.anchors ?? []).length > 0 && <ul className="place-anchors">{named.anchors!.map((anchor, index) => <li key={`${anchor.latitude},${anchor.longitude},${index}`}>
          <span id={`${id}-${index}`}>{t("{0} · 半径{1}m", coordinates(anchor), anchor.radiusMeters)}</span>
          <button type="button" className="text-button" aria-describedby={`${id}-${index}`} onClick={() => onSavePlace({ ...named, anchors: named.anchors!.filter((_, other) => other !== index), updatedAt: Date.now() })}>{t("外す")}</button>
        </li>)}</ul>}
        <button type="button" className="text-button" onClick={() => setMerging(true)}><Icon name="place" size={18}/>{t("近くの場所をまとめる")}</button>
      </div>}
      {history ? <>
        <div className="place-history-summary">
          <SummaryChip icon="place" tone="green" text={t("{0}回", history.visits.length)}/>
          <SummaryChip icon="calendarMonth" tone="teal" text={t("{0}日", history.dayCount)}/>
          <SummaryChip icon="restore" tone="amber" text={t("合計{0}", activityDurationLabel(history.totalDurationMs))}/>
        </div>
        {first && <p className="place-history-since">{t("{0}から記録", formatDate(first.startedAt))}</p>}
        <ol className="place-history-list">{days.map(({ day, visits }) => <li key={day}>
          <button type="button" className="place-history-day" onClick={() => onOpenDay(day)}>
            <span>
              <strong>{formatDate(dayDate(day))}</strong>
              {visits.map((visit) => <small key={visit.id}>{formatTime(visit.startedAt)}–{formatTime(visit.endedAt)} · {activityDurationLabel(visit.durationMs)}</small>)}
            </span>
            <Icon name="chevronRight"/>
          </button>
        </li>)}</ol>
      </> : indexError
        ? <div className="all-places-status error"><Icon name="errorOutline" size={20}/><span>{t("訪問履歴を集計できませんでした")}</span><button type="button" className="text-button" onClick={onRetryIndex}>{t("再試行")}</button></div>
        : <div className="all-places-status"><Spinner size={20}/><span>{t("過去の記録を集計しています…")}</span></div>}
    </section>
    {naming && <PlaceNameDialog current={named} onDismiss={() => setNaming(false)} onSave={(name) => { setNaming(false); onRename(place, named, name); }}/>}
    {merging && named && <MergePlaceDialog target={named} candidates={mergeCandidates(named)} onDismiss={() => setMerging(false)} onMerge={(candidate) => { setMerging(false); onMerge(named, candidate); }}/>}
  </div>;
}

type PlacePeriod = "all" | "year" | "month";
const PLACE_PERIODS: { value: PlacePeriod; label: string; days?: number }[] = [
  { value: "all", label: "全期間" },
  { value: "year", label: "1年", days: 365 },
  { value: "month", label: "30日", days: 30 },
];
const PLACE_LIST_PAGE = 50;

/** Sheet content of the all-places map: every place ever stayed at, most visited first. */
function AllPlacesSheetContent({ places, placeNames, stays, progress, error, period, selectedPlaceId, collapsed, onPeriodChange, onRetry, onSelectPlace }: { places?: AllTimeStayPlace[]; placeNames: Place[]; stays?: StaySummary[]; progress?: StayIndexProgress; /** The stay index could not be read. */ error?: boolean; period: PlacePeriod; selectedPlaceId?: string; /** The sheet is collapsed to its peek: the list is clipped. */ collapsed: boolean; onPeriodChange: (period: PlacePeriod) => void; onRetry: () => void; onSelectPlace: (place: AllTimeStayPlace) => void }) {
  const [limit, setLimit] = useState(PLACE_LIST_PAGE);
  const id = useId();
  const listRef = useRef<HTMLUListElement>(null);
  function showMore() {
    setLimit((value) => value + PLACE_LIST_PAGE);
    // On to the first added place: the button is gone after the last page.
    requestAnimationFrame(() => listRef.current?.children[limit]?.querySelector("button")?.focus());
  }
  useEffect(() => setLimit(PLACE_LIST_PAGE), [period]);
  const dayCount = useMemo(() => new Set(stays?.map((stay) => dateKey(stay.startedAt))).size, [stays]);
  return <>
    <div className="all-places-header">
      <strong role="heading" aria-level={2}>{t("滞在した場所")}</strong>
      <SegmentedControl className="segmented compact" label={t("期間")} value={period} options={PLACE_PERIODS.map((option) => ({ ...option, label: t(option.label) }))} onChange={onPeriodChange}/>
    </div>
    <div className="day-summary">
      {!places || !stays
        ? error
          ? <span className="all-places-status error"><Icon name="errorOutline" size={20}/><span>{t("過去の記録を集計できませんでした")}</span><button type="button" className="text-button" onClick={onRetry}>{t("再試行")}</button></span>
          : <span className="all-places-status"><Spinner size={20}/><span>{t("過去の記録を集計しています…{0}", progress && progress.total > 0 ? t(" {0}/{1}日", progress.done, progress.total) : "")}</span></span>
        : places.length === 0
          ? <span className="day-summary-empty">{t("この期間の滞在はありません")}</span>
          : <>
            <SummaryChip icon="place" tone="green" text={t("{0}か所", places.length)}/>
            <SummaryChip icon="calendarMonth" tone="teal" text={t("{0}日", dayCount)}/>
            <SummaryChip icon="restore" tone="amber" text={t("滞在 {0}回", stays.length)}/>
          </>}
    </div>
    {/* Below the peek the list is clipped; without inert its rows would
        still be in the tab order of the collapsed sheet. */}
    <div inert={collapsed}>
      {places && places.length > 0 && <>
        <div className="section-label-row all-places-label"><h3>{t("訪問回数の多い順")}</h3><small>{t("100m以内は同じ場所")}</small></div>
        <ul ref={listRef} className="all-places-list">{places.slice(0, limit).map((place, index) => <li key={place.id}>
          <button type="button" className={`stay-place-row${place.id === selectedPlaceId ? " selected" : ""}`} onClick={() => onSelectPlace(place)} aria-haspopup="dialog" aria-current={place.id === selectedPlaceId || undefined} aria-label={t("{0}. {1}の訪問履歴", index + 1, placeLabel(placeNames, place))} aria-describedby={`${id}-${index}`}>
            <NumberBadge value={index + 1}/>
            <div><strong>{placeLabel(placeNames, place)}</strong><small id={`${id}-${index}`}>{t("{0}回 · {1}日 · 合計{2} · 最終 {3}", place.visits.length, place.dayCount, activityDurationLabel(place.totalDurationMs), formatDate(place.lastVisitedAt))}</small></div>
            <Icon name="chevronRight" className="stay-place-chevron"/>
          </button>
        </li>)}</ul>
        {places.length > limit && <button type="button" className="text-button all-places-more" onClick={showMore}>{t("さらに表示（残り{0}か所）", places.length - limit)}</button>}
      </>}
    </div>
  </>;
}

function EmptyTimeline({ autoCapture, onStartCapture }: { autoCapture: boolean; onStartCapture: () => void }) {
  return <div className="empty-timeline">
    <IconBadge name="eventBusy" tone="neutral" size={56} iconSize={28}/>
    <strong>{t("この日の記録はありません")}</strong>
    <p>{autoCapture ? t("移動や滞在、撮影した写真がここに並びます。") : t("位置情報の記録をオンにすると、このタブを開いている間の移動や滞在がここに並びます。")}</p>
    {!autoCapture && <button type="button" className="filled-button" onClick={onStartCapture}>{t("記録を始める")}</button>}
  </div>;
}

type HomeMode = "day" | "all";

function ModeToggle({ mode, onChange }: { mode: HomeMode; onChange: (mode: HomeMode) => void }) {
  return <SegmentedControl className="mode-toggle" label={t("地図の表示")} value={mode} options={[
    { value: "day", label: t("日ごと") },
    { value: "all", label: t("すべて") },
  ]} onChange={onChange}/>;
}

function periodStart(period: PlacePeriod, now = Date.now()) {
  const days = PLACE_PERIODS.find((option) => option.value === period)?.days;
  return days === undefined ? undefined : new Date(now - days * 86_400_000).toISOString();
}

function TimelineHome({ storageId, revision, dayEvents, sleep, loadedDate, loading, stayIndex, placeNames, corrections, previews, selectedDate, currentLocation, autoCapture, captureIssue, onStartCapture, onDateChange, onSelectPhotos, onOpenSettings, onRetryIndex, onRenamePlace, onSavePlace, onMergePlace, onAddCorrections, onUndoCorrection }: { storageId: string; /** Changes whenever stored records do. */ revision: number; dayEvents: LifeEvent[]; /** Sleep that ended on the loaded day, read from the cloud. */ sleep: SleepSession[]; /** The day [dayEvents] belong to; it trails `selectedDate` while a day loads. */ loadedDate: string; /** True while the selected day is being read; [dayEvents] is then empty. */ loading: boolean; stayIndex: StayIndexState; placeNames: Place[]; corrections: Correction[]; previews: Map<string, string>; selectedDate: string; currentLocation?: CurrentLocation; autoCapture: boolean; /** Why capture is not working, when it is on but failing. */ captureIssue?: string; onStartCapture: () => void; onDateChange: (value: string) => void; onSelectPhotos: (photos: LifeEvent[]) => void; onOpenSettings: () => void; onRetryIndex: () => void; onRenamePlace: (place: MapCoordinate, current: Place | undefined, name: string) => void; onSavePlace: (place: Place) => void; onMergePlace: (target: Place, candidate: MergeCandidate) => void; onAddCorrections: (corrections: Correction[]) => void; onUndoCorrection: (correction: Correction) => void }) {
  // The corrections laid over the loaded day, oldest first.
  const dayCorrections = useMemo(() => {
    if (!loadedDate) return [];
    const { from, to } = dayRange(loadedDate);
    return corrections.filter((correction) => !correction.deleted && correction.startedAt < to && correction.endedAt >= from);
  }, [corrections, loadedDate]);
  const timeline = useMemo(() => buildTimelineSnapshot(dayEvents, { corrections: dayCorrections, places: placeNames }), [dayCorrections, dayEvents, placeNames]);
  const outliers = useMemo(() => findOutlierCandidates(timeline), [timeline]);
  const items = useMemo(() => buildSheetItems(timeline, sleep), [sleep, timeline]);
  const stayNumbers = useMemo(() => numberStays(timeline.stayClusters), [timeline]);
  const summary = useMemo(() => daySummary(timeline, sleep), [sleep, timeline]);
  const desktop = useMediaQuery(DESKTOP_QUERY);
  const [mode, setMode] = useState<HomeMode>("day");
  const [period, setPeriod] = useState<PlacePeriod>("all");
  const [expanded, setExpanded] = useState(false);
  // Collapsed, the sheet peeks only at the day header and summary: everything
  // below is clipped, and must not stay reachable by the keyboard.
  const sheetCollapsed = !desktop && !expanded;
  const [focus, setFocus] = useState<MapFocus>();
  const [historyPlace, setHistoryPlace] = useState<MapCoordinate>();
  /** The unnamed stay being named from its row. */
  const [namingPlace, setNamingPlace] = useState<MapCoordinate>();
  const [selectedPlaceId, setSelectedPlaceId] = useState<string>();
  // Naming a place changes its grouped id, so remember where it was selected.
  const selectedPlaceCoordRef = useRef<MapCoordinate | undefined>(undefined);
  const [showPlaceHistory, setShowPlaceHistory] = useState(false);
  const sheetRef = useRef<HTMLElement>(null);
  const scrollRef = useRef<HTMLDivElement>(null);
  const dragStartRef = useRef<number | undefined>(undefined);
  const periodStays = useMemo(() => {
    const from = periodStart(period);
    return from === undefined ? stayIndex.stays : stayIndex.stays?.filter((stay) => stay.startedAt >= from);
  }, [period, stayIndex.stays]);
  // Both groupings are expensive (every stay against every named anchor), so
  // each is built only while the view that shows it is open.
  const places = useMemo(
    () => mode === "all" && periodStays ? buildAllTimeStayPlaces(periodStays, placeNames) : undefined,
    [mode, periodStays, placeNames],
  );
  const historyOpen = Boolean(historyPlace) || (mode === "all" && showPlaceHistory);
  const allTimePlaces = useMemo(
    () => historyOpen && stayIndex.stays ? buildAllTimeStayPlaces(stayIndex.stays, placeNames) : undefined,
    [historyOpen, placeNames, stayIndex.stays],
  );
  const mergeCandidates = useCallback((target: Place): MergeCandidate[] => {
    const unnamed = (allTimePlaces ?? []).filter((place) => !place.placeId).map((place): MergeCandidate => ({
      id: place.id,
      label: coordinates(place),
      latitude: place.latitude,
      longitude: place.longitude,
      distanceMeters: nearestAnchorDistance(target, place),
      detail: t("{0}回 · 最終 {1}", place.visits.length, formatDate(place.lastVisitedAt)),
    }));
    const named = placeNames.filter((place) => !place.deleted && place.id !== target.id).map((place): MergeCandidate => ({
      id: place.id,
      label: place.name,
      latitude: place.latitude,
      longitude: place.longitude,
      distanceMeters: Math.min(...placeAnchors(place).map((anchor) => nearestAnchorDistance(target, anchor))),
      detail: t("名前のある場所"),
      place,
    }));
    return [...named, ...unnamed]
      .filter((candidate) => candidate.distanceMeters <= MERGE_SEARCH_METERS)
      .sort((first, second) => first.distanceMeters - second.distanceMeters)
      .slice(0, 30);
  }, [allTimePlaces, placeNames]);
  // Naming or merging changes the grouped id (`place:…` → `named:…`); keep the
  // open history sheet on the place at the coordinate it was selected at.
  const selectedPlaceCoord = selectedPlaceCoordRef.current;
  const selectedPlace = places?.find((place) => place.id === selectedPlaceId)
    ?? (selectedPlaceCoord
      ? places?.find((place) => distanceMeters(place, selectedPlaceCoord) <= STAY_PLACE_RADIUS_METERS)
      : undefined);
  // A day's stay history is read from the index, so it matches the all-places
  // map; until the index is ready the sheet shows that it is being prepared.
  const dayHistory = useMemo(() => {
    if (!historyPlace || !stayIndex.stays) return undefined;
    return stayVisitHistoryFromStays(stayIndex.stays, historyPlace, placeNames);
  }, [historyPlace, placeNames, stayIndex.stays]);

  useEffect(() => {
    setFocus(undefined);
    scrollRef.current?.scrollTo({ top: 0 });
  }, [selectedDate]);
  useEffect(() => { scrollRef.current?.scrollTo({ top: 0 }); }, [mode]);
  // Keep Leaflet's bottom controls (attribution) above the sheet, like Google Maps' padded logo.
  useEffect(() => {
    const sheet = sheetRef.current;
    const home = sheet?.parentElement;
    if (!sheet || !home) return;
    const update = () => home.style.setProperty("--sheet-inset", desktop ? "0px" : `${sheet.getBoundingClientRect().height}px`);
    update();
    const observer = new ResizeObserver(update);
    observer.observe(sheet);
    return () => observer.disconnect();
  }, [desktop]);
  // A collapsed sheet should always show the day header, not a mid-list row.
  useEffect(() => { if (!expanded) scrollRef.current?.scrollTo({ top: 0, behavior: prefersReducedMotion() ? "auto" : "smooth" }); }, [expanded]);

  const getInsets = useCallback((): MapInsets => {
    const rect = sheetRef.current?.getBoundingClientRect();
    if (!rect) return { top: MAP_TOP_INSET, right: 0, bottom: 0, left: 0 };
    if (window.matchMedia(DESKTOP_QUERY).matches) return { top: MAP_TOP_INSET, right: 0, bottom: 0, left: rect.right };
    return { top: MAP_TOP_INSET, right: 0, bottom: Math.max(0, window.innerHeight - rect.top) + 20, left: 0 };
  }, []);

  function toggleFocus(activity: TimelineActivity) {
    setFocus((current) => current?.activityId === activity.id ? undefined : mapFocus(activity));
  }

  function selectPlace(place: AllTimeStayPlace) {
    setSelectedPlaceId(place.id);
    selectedPlaceCoordRef.current = { latitude: place.latitude, longitude: place.longitude };
    setShowPlaceHistory(true);
  }

  function stayPlaceName(activity: TimelineActivity) {
    if (activity.kind !== "stay" || !activity.placeId) return undefined;
    return placeNames.find((place) => place.id === activity.placeId)?.name;
  }

  function addCorrection(kind: TimelineCorrectionKind, activity: TimelineActivity, from = activity) {
    setFocus(undefined);
    onAddCorrections([newCorrection(kind, Date.parse(from.startedAt), Date.parse(activity.endedAt))]);
  }

  /** Joining is offered when an earlier stay of the day is within a correction's reach. */
  function joinPrevious(activity: TimelineActivity) {
    if (activity.kind !== "stay") return undefined;
    const index = timeline.activities.findIndex((candidate) => candidate.id === activity.id);
    const previous = timeline.activities.slice(0, Math.max(0, index)).reverse().find((candidate) => candidate.kind === "stay");
    if (!previous || Date.parse(activity.endedAt) - Date.parse(previous.startedAt) > 24 * 60 * 60 * 1000) return undefined;
    return () => addCorrection("join_stay", activity, previous);
  }

  function openDay(day: string) {
    setHistoryPlace(undefined);
    setShowPlaceHistory(false);
    setMode("day");
    onDateChange(day);
  }

  // The day itself is not in the focus when it changes, so say it once its records are read.
  const spokenRef = useRef(loadedDate);
  useEffect(() => {
    if (loading || !loadedDate || spokenRef.current === loadedDate) return;
    const first = !spokenRef.current;
    spokenRef.current = loadedDate;
    if (first) return;
    announce([
      formatDayTitle(dayDate(loadedDate)),
      summary.distanceMeters >= 1 && formatDistance(summary.distanceMeters),
      summary.stayCount > 0 && t("滞在 {0}", summary.stayCount),
      summary.mediaCount > 0 && t("写真と動画 {0}件", summary.mediaCount),
      items.length === 0 && t("記録はありません"),
    ].filter(Boolean).join(", "));
  }, [items, loadedDate, loading, summary]);

  const map = <LeafletMap timeline={timeline} previews={previews} viewKey={loadedDate} focus={focus} currentLocation={currentLocation} places={mode === "all" ? places ?? [] : undefined} placeNames={placeNames} selectedPlaceId={selectedPlaceId} getInsets={getInsets} onSelectPhotos={onSelectPhotos} onSelectPlace={selectPlace}/>;
  // The map comes after the sheet: Tab reaches the day before the map's many markers.
  return <main className={`timeline-home${desktop ? " desktop" : ""}`}>
    <h1 className="sr-only">Remo</h1>
    <button type="button" className="skip-link" onClick={() => document.getElementById("map")?.focus()}>{t("地図へ移動")}</button>
    <div className="map-controls map-controls-start">
      <div className="map-controls-row">
        <MapControlButton id="open-settings" icon="settings" label={t("設定")} onClick={onOpenSettings}/>
        <RecordingPill recording={autoCapture} issue={captureIssue} onClick={onOpenSettings}/>
      </div>
      <ModeToggle mode={mode} onChange={setMode}/>
    </div>
    <section ref={sheetRef} className={`timeline-sheet${expanded || desktop ? " expanded" : ""}`} aria-label={mode === "all" ? t("滞在した場所") : t("この日の記録")} aria-busy={loading || undefined}>
      {!desktop && <div
        className="sheet-drag"
        role="button"
        tabIndex={0}
        aria-expanded={expanded}
        aria-label={expanded ? t("記録シートを閉じる") : t("記録シートを開く")}
        onKeyDown={(event) => { if (event.key === "Enter" || event.key === " ") { event.preventDefault(); setExpanded((value) => !value); } }}
        onPointerDown={(event) => { dragStartRef.current = event.clientY; event.currentTarget.setPointerCapture(event.pointerId); }}
        onPointerUp={(event) => {
          const start = dragStartRef.current;
          dragStartRef.current = undefined;
          if (start === undefined) return;
          const delta = event.clientY - start;
          setExpanded((value) => Math.abs(delta) < 8 ? !value : delta < 0);
        }}
      ><SheetHandle/></div>}
      <div ref={scrollRef} className="sheet-scroll">
        {mode === "all"
          ? <AllPlacesSheetContent places={places} placeNames={placeNames} stays={periodStays} progress={stayIndex.progress} error={stayIndex.error} period={period} selectedPlaceId={selectedPlaceId} collapsed={sheetCollapsed} onPeriodChange={setPeriod} onRetry={onRetryIndex} onSelectPlace={(place) => { selectPlace(place); if (!desktop) setExpanded(false); }}/>
          : <>
            <DayHeader selectedDate={selectedDate} onDateChange={onDateChange}/>
            <div className="day-summary">
              {loading
                ? <span className="all-places-status"><Spinner size={20}/><span>{t("記録を読み込んでいます…")}</span></span>
                : summary.distanceMeters < 1 && summary.stayCount === 0 && summary.mediaCount === 0 && summary.sleepMs === 0
                  ? <span className="day-summary-empty">{t("記録はありません")}</span>
                  : <>
                    {summary.distanceMeters >= 1 && <SummaryChip icon="route" tone="teal" text={formatDistance(summary.distanceMeters)}/>}
                    {summary.stayCount > 0 && <SummaryChip icon="place" tone="green" text={t("滞在 {0}", summary.stayCount)}/>}
                    {summary.mediaCount > 0 && <SummaryChip icon="photoCamera" tone="amber" text={String(summary.mediaCount)} label={t("写真と動画 {0}件", summary.mediaCount)}/>}
                    {summary.sleepMs > 0 && <SummaryChip icon="bedtime" tone="indigo" text={activityDurationLabel(summary.sleepMs)}/>}
                  </>}
            </div>
            <div inert={sheetCollapsed}>
              <WeekStrip storageId={storageId} revision={revision} selectedDate={selectedDate} onDateChange={onDateChange}/>
              {!loading && (items.length ? <>
                <div className="section-label-row"><h3>{t("タイムライン")}</h3><small>{t("{0}件", items.length)}</small></div>
                <ol className="timeline-list">{items.map((item, index) => item.kind === "sleep"
                  ? <SleepRow key={item.id} session={item.session} day={loadedDate} isFirst={index === 0} isLast={index === items.length - 1}/>
                  : item.kind === "activity"
                  ? <ActivityRow key={item.id} activity={item.activity} stayNumber={stayNumbers.get(item.id)} placeName={stayPlaceName(item.activity)} isFirst={index === 0} isLast={index === items.length - 1} selected={focus?.activityId === item.id} previews={previews} onFocus={() => { toggleFocus(item.activity); if (!desktop) setExpanded(true); }} onSelectPhotos={onSelectPhotos} onNamePlace={() => item.activity.kind === "stay" && setNamingPlace({ latitude: item.activity.latitude, longitude: item.activity.longitude })} onOpenHistory={() => item.activity.kind === "stay" && setHistoryPlace({ latitude: item.activity.latitude, longitude: item.activity.longitude })} onJoinPrevious={joinPrevious(item.activity)} onNotStay={() => addCorrection("not_stay", item.activity)}/>
                  : <PhotoGroupRow key={item.id} entries={item.entries} isFirst={index === 0} isLast={index === items.length - 1} previews={previews} onOpen={() => onSelectPhotos(item.entries)}/>)}</ol>
              </> : <EmptyTimeline autoCapture={autoCapture} onStartCapture={onStartCapture}/>)}
              {!loading && <DayCorrectionsSection outliers={outliers} corrections={dayCorrections} onExclude={() => { setFocus(undefined); onAddCorrections(outliers.map((outlier) => newCorrection("exclude", outlier.startedAt, outlier.endedAt))); }} onUndo={onUndoCorrection}/>}
              {!loading && timeline.stayPlaces.length > 0 && <StayPlacesSection key={selectedDate} places={timeline.stayPlaces} placeNames={placeNames} onOpenHistory={(place) => setHistoryPlace({ latitude: place.latitude, longitude: place.longitude })}/>}
            </div>
          </>}
      </div>
    </section>
    {map}
    {namingPlace && <PlaceNameDialog onDismiss={() => setNamingPlace(undefined)} onSave={(name) => { setNamingPlace(undefined); onRenamePlace(namingPlace, undefined, name); }}/>}
    {mode === "day" && historyPlace && <PlaceHistorySheet history={dayHistory} place={historyPlace} placeNames={placeNames} mergeCandidates={mergeCandidates} indexError={stayIndex.error} onRetryIndex={onRetryIndex} onClose={() => setHistoryPlace(undefined)} onOpenDay={openDay} onRename={onRenamePlace} onSavePlace={onSavePlace} onMerge={onMergePlace}/>}
    {mode === "all" && showPlaceHistory && selectedPlace && <PlaceHistorySheet history={historyOf(selectedPlace.visits)} place={selectedPlace} placeNames={placeNames} mergeCandidates={mergeCandidates} indexError={stayIndex.error} onRetryIndex={onRetryIndex} onClose={() => setShowPlaceHistory(false)} onOpenDay={openDay} onRename={onRenamePlace} onSavePlace={onSavePlace} onMerge={onMergePlace}/>}
  </main>;
}

// ---- Photos ---------------------------------------------------------------

function PhotoListSheet({ photos, previews, signedIn, onClose, onEditLocation }: { photos: LifeEvent[]; previews: Map<string, string>; signedIn: boolean; onClose: () => void; onEditLocation: (photo: LifeEvent) => void }) {
  const [selectedPhoto, setSelectedPhoto] = useState<{ photo: LifeEvent; url?: string; digest?: string }>();
  const [remotePhotos, setRemotePhotos] = useState<Map<string, Array<{ url: string; digest: string }>>>(new Map());
  const sorted = useMemo(() => [...photos].sort((a, b) => a.startedAt.localeCompare(b.startedAt)), [photos]);
  // The previews on screen arrive while the sheet is open; reading through a
  // ref keeps them from restarting (and revoking) this load.
  const previewsRef = useRef(previews);
  previewsRef.current = previews;
  useEffect(() => {
    // Without an account there is no backup to read the other previews from.
    if (!signedIn) return;
    let cancelled = false;
    const controller = new AbortController();
    const urls: string[] = [];
    // A record of one photo that already has its preview needs no request. The
    // preview on screen is only the first of several, so those are read too. A
    // video needs its digest to find the clip that plays.
    const missing = sorted.filter((photo) => photo.photoCount > 1 || photo.mediaType === "video" || !previewsRef.current.has(photo.id));
    void (async () => {
      for (let index = 0; index < missing.length && !cancelled; index += REMOTE_PREVIEW_CONCURRENCY) {
        await Promise.all(missing.slice(index, index + REMOTE_PREVIEW_CONCURRENCY).map(async (photo) => {
          // Videos back up their poster-frame preview like photos.
          const remote = await loadRemotePhotoPreviews(photo.id, controller.signal).catch(() => []);
          if (cancelled) return;
          const images = remote.map(({ digest, blob }) => ({ digest, url: URL.createObjectURL(blob) }));
          urls.push(...images.map((image) => image.url));
          setRemotePhotos((current) => new Map(current).set(photo.id, images));
        }));
      }
    })();
    return () => { cancelled = true; controller.abort(); urls.forEach((url) => URL.revokeObjectURL(url)); };
  }, [signedIn, sorted]);
  const first = formatTime(sorted[0].startedAt);
  const last = formatTime(sorted.at(-1)!.startedAt);
  const modalRef = useModalFocus<HTMLElement>();
  useEscape(onClose);
  return <div className="scrim sheet-scrim" onMouseDown={(event) => event.target === event.currentTarget && onClose()}>
    <section ref={modalRef} data-modal tabIndex={-1} className="modal-sheet" role="dialog" aria-modal="true" aria-label={t("写真と動画")}>
      <SheetHandle/>
      <header className="modal-sheet-header">
        <div><h2>{t("写真と動画")}</h2><p>{mediaSummaryOf(sorted)} · {first === last ? first : `${first}–${last}`}</p></div>
        <IconButton icon="close" label={t("閉じる")} onClick={onClose}/>
      </header>
      <div className="photo-grid">{sorted.flatMap((photo) => {
        const remote = remotePhotos.get(photo.id);
        const images: Array<{ url?: string; digest?: string }> = remote?.length ? remote : [{ url: previews.get(photo.id) }];
        return images.map(({ url, digest }, index) => <div className="photo-grid-tile" key={`${photo.id}:${index}`}>
          <PhotoThumb event={photo} preview={url} onClick={() => setSelectedPhoto({ photo, url, digest })} large/>
          <span className="photo-grid-meta" aria-hidden="true"><time>{formatTime(photo.startedAt)}</time>{index === 0 && photo.photoCount > 1 && <small>{photo.photoCount}</small>}</span>
        </div>);
      })}</div>
    </section>
    {selectedPhoto && <PhotoViewer photo={selectedPhoto.photo} imageUrl={selectedPhoto.url} digest={selectedPhoto.digest} onClose={() => setSelectedPhoto(undefined)} onEdit={() => { setSelectedPhoto(undefined); onEditLocation(selectedPhoto.photo); }}/>}
  </div>;
}

/** How long each still frame of a video without a clip stays on screen. */
const VIDEO_FRAME_MS = 1_200;

/** The still frames of a video that has no clip in the backup, one after another once started. */
function VideoFrames({ posterUrl, frameUrls, onFail }: { posterUrl: string; frameUrls: string[]; onFail: () => void }) {
  const [index, setIndex] = useState<number>();
  useEffect(() => {
    if (index === undefined) return;
    const timer = window.setTimeout(() => setIndex(index + 1 < frameUrls.length ? index + 1 : undefined), VIDEO_FRAME_MS);
    return () => window.clearTimeout(timer);
  }, [index, frameUrls.length]);
  return <button type="button" className="photo-viewer-frames" aria-label={index === undefined ? t("動画のコマを順に表示") : t("コマの表示を止める")} onClick={() => setIndex(index === undefined ? 0 : undefined)}>
    <img src={index === undefined ? posterUrl : frameUrls[index]} crossOrigin={index === undefined ? undefined : "use-credentials"} alt={t("選択した動画のコマ")} onError={() => index === undefined ? onFail() : setIndex(undefined)}/>
    {index === undefined && <Icon name="playCircle" size={56} className="photo-viewer-play"/>}
  </button>;
}

function PhotoViewer({ photo, imageUrl, digest, onClose, onEdit }: { photo: LifeEvent; imageUrl?: string; digest?: string; onClose: () => void; onEdit: () => void }) {
  const isVideo = photo.mediaType === "video";
  const [video, setVideo] = useState<RemoteVideo>();
  useEffect(() => {
    setVideo(undefined);
    if (!isVideo || !digest) return;
    const controller = new AbortController();
    loadRemoteVideo(photo.id, digest, controller.signal).then(setVideo, () => undefined);
    return () => controller.abort();
  }, [isVideo, photo.id, digest]);
  const clipUrl = video?.clipUrl;
  const [failed, setFailed] = useState(false);
  useEffect(() => setFailed(false), [imageUrl]);
  const modalRef = useModalFocus<HTMLDivElement>();
  useEscape(onClose);
  return <div ref={modalRef} data-modal tabIndex={-1} className="photo-viewer" role="dialog" aria-modal="true" aria-label={t("メディアを拡大表示")}>
    {clipUrl
      ? <video className="photo-viewer-video" src={clipUrl} poster={imageUrl} crossOrigin="use-credentials" controls playsInline preload="metadata" onError={() => setVideo((current) => current && { ...current, clipUrl: undefined })}/>
      : imageUrl && !failed && video?.frameUrls.length
      ? <VideoFrames posterUrl={imageUrl} frameUrls={video.frameUrls} onFail={() => setFailed(true)}/>
      : imageUrl && !failed
      ? <img src={imageUrl} alt={isVideo ? t("選択した動画のサムネイル") : t("選択した写真")} onError={() => setFailed(true)}/>
      : <div className="photo-viewer-missing"><Icon name="imageNotSupported" size={40}/><strong>{failed ? t("画像を表示できませんでした") : t("この端末に画像がありません")}</strong><span>{failed ? t("通信環境を確認して、もう一度開いてください") : t("撮影日時と位置の記録だけが残っています")}</span></div>}
    {isVideo && imageUrl && !failed && !clipUrl && !video?.frameUrls.length && <span className="photo-viewer-kind"><Icon name="videocam" size={18}/>{t("最初のコマだけがバックアップされています")}</span>}
    <div className="photo-viewer-top">
      <IconButton icon="close" label={t("閉じる")} onClick={onClose}/>
      <div><strong>{formatDayTime(photo.startedAt)}</strong><span>{eventMediaSummary(photo)}</span></div>
    </div>
    <div className="photo-viewer-bottom">
      <span>{coordinates(photo)}{isEstimatedPhotoLocation(photo) && <small>{t("位置ログから推定")}</small>}</span>
      <button type="button" className="tonal-button on-dark" onClick={onEdit}><Icon name="editLocationAlt" size={18}/>{t("位置を補正")}</button>
    </div>
  </div>;
}

function LocationPicker({ value, onChange }: { value?: MapCoordinate; onChange: (value: MapCoordinate) => void }) {
  const elementRef = useRef<HTMLDivElement>(null);
  const mapRef = useRef<L.Map | null>(null);
  const markerRef = useRef<L.CircleMarker | null>(null);
  const onChangeRef = useRef(onChange);
  useEffect(() => { onChangeRef.current = onChange; }, [onChange]);
  useEffect(() => {
    const element = elementRef.current;
    if (!element) return;
    const map = L.map(element, { attributionControl: true, zoomControl: false, minZoom: 2, maxZoom: MAP_MAX_ZOOM, ...mapMotion() }).setView(value ? [value.latitude, value.longitude] : DEFAULT_CENTER, value ? 16 : 11);
    map.attributionControl.setPrefix(false);
    L.tileLayer(TILE_URL, { maxZoom: MAP_MAX_ZOOM, attribution: TILE_ATTRIBUTION }).addTo(map);
    map.on("click", (event) => onChangeRef.current({ latitude: Number(event.latlng.lat.toFixed(6)), longitude: Number(event.latlng.lng.toFixed(6)) }));
    mapRef.current = map;
    window.setTimeout(() => map.invalidateSize(), 0);
    return () => { map.remove(); mapRef.current = null; markerRef.current = null; };
  }, []);
  useEffect(() => {
    const map = mapRef.current;
    if (!map) return;
    if (!value) {
      markerRef.current?.remove();
      markerRef.current = null;
      return;
    }
    if (!markerRef.current) markerRef.current = L.circleMarker([value.latitude, value.longitude], { radius: 9, color: "#ffffff", weight: 3, fillColor: "#2f5a45", fillOpacity: 1, className: "picker-marker" }).addTo(map);
    else markerRef.current.setLatLng([value.latitude, value.longitude]);
    map.setView([value.latitude, value.longitude], Math.max(map.getZoom(), 16), { animate: !prefersReducedMotion() });
  }, [value]);
  return <div className="location-picker">
    <div className="location-picker-map" ref={elementRef} role="application" aria-label={t("補正後の写真位置を選ぶ地図")} aria-description={t(MAP_KEYS_HINT)}/>
    <span className="location-picker-hint">{t("地図をタップして位置を選択")}</span>
    <button type="button" className="location-picker-centre" onClick={() => {
      const centre = mapRef.current?.getCenter().wrap();
      if (!centre) return;
      onChange({ latitude: Number(centre.lat.toFixed(6)), longitude: Number(centre.lng.toFixed(6)) });
      announce(coordinates({ latitude: centre.lat, longitude: centre.lng }));
    }}><Icon name="myLocation" size={18}/>{t("地図の中央に設定")}</button>
  </div>;
}

function editableCoordinate(value?: number) { return value === undefined ? "" : value.toFixed(6); }

function locationSourceLabel(event: LifeEvent) {
  if (!hasUsableCoordinates(event)) return t("位置情報なし");
  if (event.locationSource === "inferred") return t("位置ログから補正済み");
  if (event.locationSource === "manual") return t("手動で補正済み");
  return t("撮影時の位置");
}

function formatSuggestionTime(value: number) {
  const minutes = Math.floor(value / 60_000);
  return minutes < 1 ? t("1分以内") : t("約{0}分以内", minutes);
}

function formatSuggestionDistance(value?: number) {
  if (value === undefined) return t("元の位置との距離は不明");
  return value < 1000 ? t("元の位置から約{0}m", Math.floor(value)) : t("元の位置から約{0}km", (value / 1000).toFixed(1));
}

function ActionRow({ icon, title, subtitle, danger = false, trailing, onClick, expanded, as = "button", children }: { /** Of what the row opens below itself. */ expanded?: boolean; icon: IconName; title: string; subtitle?: string; danger?: boolean; trailing?: ReactNode; onClick?: () => void; as?: "button" | "label" | "div"; children?: ReactNode }) {
  const content = <>
    <Icon name={icon} className="action-row-icon"/>
    <span className="action-row-text"><strong>{title}</strong>{subtitle && <small>{subtitle}</small>}</span>
    {trailing}
    {children}
  </>;
  const className = `action-row${danger ? " danger" : ""}${onClick || as === "label" ? " interactive" : ""}`;
  if (as === "label") return <label className={className}>{content}</label>;
  if (as === "div" || !onClick) return <div className={className} onClick={onClick}>{content}</div>;
  return <button type="button" className={className} onClick={onClick} aria-expanded={expanded}>{content}</button>;
}

function PhotoLocationScreen({ event, events, onClose, onUpdate, onDelete }: { event: LifeEvent; events: LifeEvent[]; onClose: () => void; onUpdate: (event: LifeEvent) => void; onDelete: () => void }) {
  const [latitudeText, setLatitudeText] = useState(editableCoordinate(event.latitude));
  const [longitudeText, setLongitudeText] = useState(editableCoordinate(event.longitude));
  const [showManualInput, setShowManualInput] = useState(false);
  const [confirmDelete, setConfirmDelete] = useState(false);
  useEffect(() => {
    setLatitudeText(editableCoordinate(event.latitude));
    setLongitudeText(editableCoordinate(event.longitude));
  }, [event.id, event.latitude, event.longitude]);
  const modalRef = useModalFocus<HTMLDivElement>();
  useEscape(onClose);
  const coordinate = useMemo(() => {
    const latitude = Number(latitudeText.trim());
    const longitude = Number(longitudeText.trim());
    return latitudeText.trim() && longitudeText.trim() && hasUsableCoordinates({ latitude, longitude }) ? { latitude, longitude } : undefined;
  }, [latitudeText, longitudeText]);
  const current = hasUsableCoordinates(event) ? { latitude: event.latitude, longitude: event.longitude } : undefined;
  const original = hasUsableCoordinates({ latitude: event.originalLatitude, longitude: event.originalLongitude }) ? { latitude: event.originalLatitude!, longitude: event.originalLongitude! } : undefined;
  const suggestion = useMemo(() => event.locationSource === "inferred" || event.photoLocationAutoPlacementDisabled === true ? undefined : suggestPhotoLocation(event, events), [event, events]);
  const changed = coordinate !== undefined && (!current || editableCoordinate(coordinate.latitude) !== editableCoordinate(current.latitude) || editableCoordinate(coordinate.longitude) !== editableCoordinate(current.longitude));

  function save(next: MapCoordinate | undefined, source: "exif" | "inferred" | "manual" | "removed") {
    const originalCoordinate = original ?? current;
    const updated: LifeEvent = {
      ...event,
      ...(originalCoordinate ? { originalLatitude: originalCoordinate.latitude, originalLongitude: originalCoordinate.longitude } : {}),
      locationSource: source,
      photoLocationAutoPlacementDisabled: source === "exif",
      updatedAt: new Date().toISOString(),
    };
    if (next) {
      updated.latitude = next.latitude;
      updated.longitude = next.longitude;
    } else {
      delete updated.latitude;
      delete updated.longitude;
    }
    onUpdate(updated);
  }

  return <div ref={modalRef} data-modal tabIndex={-1} className="full-screen" role="dialog" aria-modal="true" aria-label={t("写真の位置")}>
    <header className="screen-header">
      <IconButton icon="close" label={t("閉じる")} onClick={onClose}/>
      <div><h2>{t("写真の位置")}</h2><p>{formatDayTime(event.startedAt)} · {eventMediaSummary(event)}</p></div>
    </header>
    <div className="screen-body">
      <div className="screen-column">
        <LocationPicker value={coordinate} onChange={(value) => { setLatitudeText(editableCoordinate(value.latitude)); setLongitudeText(editableCoordinate(value.longitude)); }}/>
        <div className="location-source" role="status">
          <strong>{locationSourceLabel(event)}</strong>
          <span>{coordinates(event)}</span>
          {original && (!current || editableCoordinate(original.latitude) !== editableCoordinate(current.latitude) || editableCoordinate(original.longitude) !== editableCoordinate(current.longitude)) && <small>{t("撮影時の位置  {0}", coordinates(original))}</small>}
        </div>
        {suggestion && <div className="suggestion-card">
          <Icon name="autoFixHigh" className="tint-green"/>
          <div><strong>{t("位置ログから候補があります")}</strong><span>{t("撮影の{0} · {1}", formatSuggestionTime(suggestion.timeDistanceMs), formatSuggestionDistance(suggestion.distanceFromOriginalMeters))}</span></div>
          <button type="button" className="text-button" onClick={() => {
            setLatitudeText(editableCoordinate(suggestion.latitude));
            setLongitudeText(editableCoordinate(suggestion.longitude));
            save(suggestion, "inferred");
          }}>{t("適用")}</button>
        </div>}
        <div className="grouped-surface">
          <ActionRow icon={showManualInput ? "expandLess" : "expandMore"} title={t("緯度・経度を入力")} expanded={showManualInput} onClick={() => setShowManualInput((value) => !value)}/>
          {showManualInput && <form id="coordinate-form" className="coordinate-fields" noValidate onSubmit={(submit) => { submit.preventDefault(); if (changed) save(coordinate, "manual"); }}>
            <TextField label={t("緯度")} inputMode="decimal" value={latitudeText} onChange={(input) => setLatitudeText(input.target.value)}/>
            <TextField label={t("経度")} inputMode="decimal" value={longitudeText} onChange={(input) => setLongitudeText(input.target.value)}/>
            {!coordinate && (latitudeText.trim() || longitudeText.trim()) && <p className="field-error" role="alert">{t("緯度・経度を数値で入力してください")}</p>}
            {/* Two fields only submit with Enter when the form has a submit button. */}
            <button type="submit" hidden/>
          </form>}
          {original && event.locationSource !== "exif" && <ActionRow icon="restore" title={t("撮影時の位置に戻す")} onClick={() => {
            setLatitudeText(editableCoordinate(original.latitude));
            setLongitudeText(editableCoordinate(original.longitude));
            save(original, "exif");
          }}/>}
          {current && <ActionRow icon="locationOff" title={t("位置情報を削除")} onClick={() => save(undefined, "removed")}/>}
          <ActionRow icon="deleteOutline" title={t("この写真の記録を削除")} danger onClick={() => setConfirmDelete(true)}/>
        </div>
      </div>
    </div>
    <footer className="screen-footer"><button type="button" className="filled-button wide" disabled={!changed} onClick={() => save(coordinate, "manual")}>{t("この位置で保存")}</button></footer>
    {confirmDelete && <ConfirmDeleteDialog title={t("この写真の記録を削除しますか？")} message={t("Remoのタイムラインから削除します。端末の写真そのものは削除されません。")} onDismiss={() => setConfirmDelete(false)} onConfirm={onDelete}/>}
  </div>;
}

function LocationRecordDialog({ event, onClose, onDelete }: { event: LifeEvent; onClose: () => void; onDelete: () => void }) {
  const [confirmDelete, setConfirmDelete] = useState(false);
  if (confirmDelete) return <ConfirmDeleteDialog title={t("この位置の記録を削除しますか？")} message={t("この操作は元に戻せません。")} onDismiss={() => setConfirmDelete(false)} onConfirm={onDelete}/>;
  return <Dialog title={t("位置の記録")} onDismiss={onClose} actions={<>
    <button type="button" className="text-button danger" onClick={() => setConfirmDelete(true)}>{t("削除")}</button>
    <button type="button" className="text-button" onClick={onClose}>{t("閉じる")}</button>
  </>}><p className="dialog-strong">{formatDate(event.startedAt)} {formatTime(event.startedAt)}</p><p className="tabular">{coordinates(event)}</p></Dialog>;
}

// ---- Settings -------------------------------------------------------------

function SettingsGroup({ title, children }: { title: string; children: ReactNode }) {
  return <section className="settings-group"><h2>{title}</h2><div className="grouped-surface">{children}</div></section>;
}

const Chevron = () => <Icon name="chevronRight" size={20} className="chevron"/>;

function formatBytes(bytes: number) {
  if (bytes < 1024) return `${Math.max(0, Math.round(bytes))} B`;
  if (bytes < 1024 * 1024) return `${Math.round(bytes / 1024)} KB`;
  if (bytes < 1024 * 1024 * 1024) return `${(bytes / 1024 / 1024).toFixed(1)} MB`;
  return `${(bytes / 1024 / 1024 / 1024).toFixed(1)} GB`;
}

function storageSubtitle(usage: StorageUsage | undefined, eventCount: number) {
  const records = t("{0}件の記録", eventCount.toLocaleString("ja-JP"));
  if (!usage) return records;
  const used = t("{0} · {1} / {2}使用", records, formatBytes(usage.usageBytes), formatBytes(usage.quotaBytes));
  return usage.persisted ? used : t("{0}（ブラウザが容量不足時に削除する可能性があります。エクスポートかバックアップをおすすめします）", used);
}

function SettingsScreen({ user, captureEnabled, captureIssue, syncState, rejectedCount, lastBackupAt, eventCount, storage, onBack, onToggleCapture, onAddPhotos, onExport, onImport, onDeleteAll, onBackup, onOpenAuth, onSignOut, onDeleteAccount, onChangeEmail, onChangePassword, onOpenApiTokens }: {
  user?: { id: string; email: string };
  captureEnabled: boolean;
  captureIssue?: string;
  syncState: string;
  rejectedCount: number;
  lastBackupAt?: string;
  eventCount: number;
  storage?: StorageUsage;
  onBack: () => void;
  onToggleCapture: () => void;
  onAddPhotos: (event: ChangeEvent<HTMLInputElement>) => void;
  onExport: () => void;
  onImport: (event: ChangeEvent<HTMLInputElement>) => void;
  onDeleteAll: () => void;
  onBackup: () => void;
  onOpenAuth: () => void;
  onSignOut: () => void;
  onDeleteAccount: () => void;
  onChangeEmail: () => void;
  onChangePassword: () => void;
  onOpenApiTokens: () => void;
}) {
  const [licenses, setLicenses] = useState<LicenseKind>();
  // Says how a backup ended, not that one is running.
  const previousSyncRef = useRef(syncState);
  useEffect(() => {
    if (previousSyncRef.current === t(SYNC_RUNNING) && syncState !== previousSyncRef.current) announce(syncState);
    previousSyncRef.current = syncState;
  }, [syncState]);
  const modalRef = useModalFocus<HTMLDivElement>();
  useEscape(onBack);
  return <div ref={modalRef} data-modal tabIndex={-1} className="settings-screen" role="dialog" aria-modal="true" aria-label={t("設定")}>
    <header className="top-app-bar"><IconButton icon="arrowBack" label={t("戻る")} onClick={onBack}/><h1>{t("設定")}</h1></header>
    <div className="settings-content">
      <SettingsGroup title={t("記録")}>
        <ActionRow icon="locationOn" title={t("位置情報の記録")} subtitle={captureEnabled ? captureIssue ?? t("移動中は10秒、静止時は5分ごとに記録（タブの表示中のみ）") : t("停止中")} as="div" onClick={onToggleCapture} trailing={<Switch checked={captureEnabled} onChange={onToggleCapture} label={t("位置情報の記録")}/>}/>
        <ActionRow icon="addPhotoAlternate" title={t("写真と動画を追加")} subtitle={t("撮影日時と位置をタイムラインに表示します")} as="label" trailing={<Chevron/>}><input type="file" accept="image/*,video/*" multiple className="sr-only" aria-label={t("写真と動画を追加")} onChange={onAddPhotos}/></ActionRow>
      </SettingsGroup>
      {user ? <SettingsGroup title={t("バックアップ")}>
        <ActionRow icon={lastBackupAt ? "cloudDone" : "cloudUpload"} title={syncState} subtitle={lastBackupAt ? t("最終バックアップ {0}", formatBackupTime(lastBackupAt)) : t("まだバックアップされていません")} trailing={<button type="button" className="text-button" aria-label={t("今すぐバックアップ")} onClick={onBackup}>{t("今すぐ")}</button>}/>
        {rejectedCount > 0 && <ActionRow icon="errorOutline" title={t("バックアップできない記録 {0}件", rejectedCount)} subtitle={t("サーバーが受け付けなかった記録です。編集すると再送します")} as="div"/>}
        <ActionRow icon="key" title={t("AIツールとの接続（MCP）")} subtitle={t("バックアップした滞在・移動・写真をAIツールから読み取り、編集できるようにします")} trailing={<Chevron/>} onClick={onOpenApiTokens}/>
      </SettingsGroup> : <section className="settings-group"><h2>{t("バックアップ")}</h2><div className="grouped-surface backup-card">
        <div><Icon name="cloudUpload" className="tint-green"/><span><strong>{t("クラウドにバックアップ")}</strong><small>{t("ログインすると記録と、写真・動画の縮小画像をバックアップします。元の写真と動画は送信しません。")}</small></span></div>
        <button type="button" className="filled-button wide" onClick={onOpenAuth}>{t("ログイン・新規登録")}</button>
      </div></section>}
      {user && <SettingsGroup title={t("アカウント")}>
        <ActionRow icon="person" title={user.email} subtitle={t("ログイン中")}/>
        <ActionRow icon="email" title={t("メールアドレスを変更")} trailing={<Chevron/>} onClick={onChangeEmail}/>
        <ActionRow icon="lock" title={t("パスワードを変更")} trailing={<Chevron/>} onClick={onChangePassword}/>
        <ActionRow icon="logout" title={t("ログアウト")} onClick={onSignOut}/>
        <ActionRow icon="personRemove" title={t("アカウントを削除")} danger onClick={onDeleteAccount}/>
      </SettingsGroup>}
      <DisplaySettings accountId={user?.id}/>
      <SettingsGroup title={t("データ")}>
        <ActionRow icon="storage" title={t("このブラウザの保存容量")} subtitle={storageSubtitle(storage, eventCount)}/>
        <ActionRow icon="iosShare" title={t("JSONをエクスポート")} subtitle={t("期間を指定して位置と写真の情報を書き出します")} trailing={<Chevron/>} onClick={onExport}/>
        <ActionRow icon="fileOpen" title={t("JSONをインポート")} subtitle={t("書き出したファイルから記録を読み込みます")} as="label" trailing={<Chevron/>}><input type="file" accept="application/json,.json" className="sr-only" aria-label={t("JSONをインポート")} onChange={onImport}/></ActionRow>
      </SettingsGroup>
      <SettingsGroup title={t("法的情報")}>
        <ActionRow icon="description" title={t("オープンソースライセンス")} trailing={<Chevron/>} onClick={() => setLicenses("openSource")}/>
        <ActionRow icon="category" title={t("同梱アセット")} trailing={<Chevron/>} onClick={() => setLicenses("bundledAssets")}/>
      </SettingsGroup>
      <SettingsGroup title={t("削除")}>
        <ActionRow icon="deleteOutline" title={t("すべての記録を削除")} danger onClick={onDeleteAll}/>
      </SettingsGroup>
      <p className="settings-footnote">Remo Web<br/>{t("記録はこのブラウザに保存されます。ログイン中は、記録と、写真・動画の縮小画像をバックアップします")}</p>
    </div>
    {licenses && <LicensesDialog kind={licenses} onDismiss={() => setLicenses(undefined)}/>}
  </div>;
}

const THEMES: readonly { value: Theme; label: string }[] = [
  { value: "system", label: "システム" },
  { value: "light", label: "ライト" },
  { value: "dark", label: "ダーク" },
];
/** Each under its own name. */
const LANGUAGES: readonly { value: Language; label: string }[] = [{ value: "ja", label: "日本語" }, { value: "en", label: "English" }];

/** Works without an account; while signed in the choices follow it to other devices. */
function DisplaySettings({ accountId }: { accountId?: string }) {
  const { theme = "system" } = usePreferences();
  // Without a connection the choice is saved at the next sync.
  const choose = (choice: Preferences) => void choosePreference(choice, accountId).catch(() => undefined);
  return <SettingsGroup title={t("表示")}>
    <ActionRow icon="contrast" title={t("テーマ")} as="div" trailing={<select className="settings-select" aria-label={t("テーマ")} value={theme} onChange={(event) => choose({ theme: event.target.value as Theme })}>
      {THEMES.map((option) => <option key={option.value} value={option.value}>{t(option.label)}</option>)}
    </select>}/>
    <ActionRow icon="language" title={t("言語")} as="div" trailing={<select className="settings-select" aria-label={t("言語")} value={useLanguage()} onChange={(event) => choose({ language: event.target.value as Language })}>
      {LANGUAGES.map((option) => <option key={option.value} value={option.value}>{option.label}</option>)}
    </select>}/>
  </SettingsGroup>;
}

function AccountDeletionDialog({ onDismiss, onDeleted }: { onDismiss: () => void; onDeleted: () => void }) {
  const [password, setPassword] = useState("");
  const [error, setError] = useState<string>();
  const [deleting, setDeleting] = useState(false);
  async function submit() {
    setDeleting(true);
    setError(undefined);
    let result: Awaited<ReturnType<typeof deleteAccount>>;
    try { result = await deleteAccount(password); } catch { result = "failed"; }
    setDeleting(false);
    if (result === "deleted") { onDeleted(); return; }
    setError(result === "invalid_password" ? t("パスワードが正しくありません")
      : result === "rate_limited" ? t("試行回数が多すぎます。しばらくしてから再度お試しください")
      : t("アカウントを削除できませんでした。通信環境を確認してください"));
  }
  const canSubmit = password.length > 0 && !deleting;
  return <Dialog icon="personRemove" iconTone="danger" title={t("アカウントを削除しますか？")} onDismiss={() => { if (!deleting) onDismiss(); }} actions={<>
    <button type="button" className="text-button" disabled={deleting} onClick={onDismiss}>{t("キャンセル")}</button>
    <button type="button" className="text-button danger" disabled={!canSubmit} onClick={() => void submit()}>{deleting ? t("削除中…") : t("削除する")}</button>
  </>}>
    <p>{t("アカウントとクラウドのバックアップを削除します。この操作は元に戻せません。このブラウザの記録は残ります。")}</p>
    <form onSubmit={(event) => { event.preventDefault(); if (canSubmit) void submit(); }}><TextField label={t("パスワード")} type="password" autoComplete="current-password" value={password} disabled={deleting} error={error} onChange={(event) => { setPassword(event.target.value); setError(undefined); }}/></form>
  </Dialog>;
}

function DateField({ label, value, onChange }: { label: string; value: string; onChange: (value: string) => void }) {
  return <div className="date-field date-control">
    <span><small>{label}</small><strong>{formatDate(dayDate(value))}</strong></span>
    <Icon name="calendarMonth" size={20}/>
    <DateInput label={label} value={value} onChange={onChange}/>
  </div>;
}

function ExportRangeDialog({ storageId, range, exporting, onChange, onClose, onExport }: { storageId: string; range: ExportRange; exporting: boolean; onChange: (range: ExportRange) => void; onClose: () => void; onExport: () => void }) {
  const invalid = range.from > range.to;
  // Counted from storage a day at a time; the records are not kept in memory.
  const [summary, setSummary] = useState<ExportSummary | "failed">();
  useEffect(() => {
    setSummary(undefined);
    if (invalid) return;
    const controller = new AbortController();
    void summarizeRange(storageId, range, controller.signal).then((result) => { if (result) setSummary(result); }).catch(() => { if (!controller.signal.aborted) setSummary("failed"); });
    return () => controller.abort();
  }, [invalid, range, storageId]);
  return <Dialog title={t("JSONをエクスポート")} onDismiss={onClose} actions={<>
    <button type="button" className="text-button" onClick={onClose}>{t("キャンセル")}</button>
    <button type="button" className="text-button" disabled={invalid || exporting} onClick={onExport}>{exporting ? t("書き出し中…") : t("書き出す")}</button>
  </>}>
    <div className="date-fields">
      <DateField label={t("開始日")} value={range.from} onChange={(from) => onChange({ ...range, from })}/>
      <DateField label={t("終了日")} value={range.to} onChange={(to) => onChange({ ...range, to })}/>
    </div>
    <p className={`export-summary${invalid ? " invalid" : ""}`} role="status">{invalid ? t("終了日は開始日以降にしてください") : summary === "failed" ? t("件数を確認できませんでした") : summary ? t("位置 {0}件 · 写真と動画 {1}件", summary.locationCount, summary.photoCount) : t("件数を確認しています…")}</p>
  </Dialog>;
}

// ---- Stay index -----------------------------------------------------------

type StayIndexProgress = { done: number; total: number };
type StayIndexState = { stays?: StaySummary[]; progress?: StayIndexProgress; error?: boolean };

/** Continuous capture changes today's records every few seconds; batch those updates. */
const STAY_INDEX_DEBOUNCE_MS = 1000;
/** Today's stays are detected again at most this often (a sample arrives every 10 s). */
const STAY_INDEX_TODAY_INTERVAL_MS = 30_000;

function currentTimeZone() {
  return Intl.DateTimeFormat().resolvedOptions().timeZone;
}

/**
 * Every stay across all days. Past days come from the device-local cache; the
 * storage layer records which days had a record written or removed, and only
 * those are detected again. Today is always fresh. [revision] changes whenever
 * the stored records change.
 */
function useStayIndex(storageId: string, revision: number, epoch: number): StayIndexState {
  const [state, setState] = useState<StayIndexState>({});
  const cacheRef = useRef<StayIndexCache | undefined>(undefined);
  // Today's stays from the last detection, kept while a run skips it.
  const openStaysRef = useRef<StaySummary[]>([]);
  const todayDetectedAtRef = useRef(0);
  // Bumped when a run skipped today, so the skipped change is still detected
  // once the interval has passed even if no further record arrives.
  const [catchUp, setCatchUp] = useState(0);
  // A clear or an account switch deletes the stored index; the copy in memory
  // has to go too, or the all-places views keep showing removed stays.
  useEffect(() => {
    cacheRef.current = undefined;
    openStaysRef.current = [];
    todayDetectedAtRef.current = 0;
    setState({});
  }, [epoch]);
  useEffect(() => {
    const controller = new AbortController();
    let catchUpTimer: number | undefined;
    const timer = window.setTimeout(() => {
      void (async () => {
        setState((current) => current.error ? { ...current, error: false } : current);
        const timeZone = currentTimeZone();
        const today = dateKey(new Date());
        let cache = cacheRef.current;
        if (!cache || cache.timeZone !== timeZone) {
          cache = parseStayIndexCache(await loadStayIndexCache(storageId), timeZone).cache;
          if (controller.signal.aborted) return;
          cacheRef.current = cache;
        }
        const dirty = await loadDirtyDays(storageId);
        const corrections = (await loadCorrections(storageId)).filter((correction) => !correction.deleted);
        // The first pass covers every recorded day; an interrupted pass
        // continues with the days it has not reached.
        const days = cache.complete
          ? dirty.map((entry) => entry.day)
          : [...(await listRecordedDays(storageId)).filter((day) => !cache.days[day]), ...dirty.map((entry) => entry.day)];
        if (controller.signal.aborted) return;
        const result = await refreshStayIndex(cache, days, (day) => loadDayEvents(storageId, day), {
          today,
          corrections,
          signal: controller.signal,
          onProgress: (done, total) => setState((current) => ({ ...current, progress: { done, total } })),
        });
        const processed = new Set(result.processed);
        await clearDirtyDays(storageId, dirty.filter((entry) => processed.has(entry.day)));
        let changed = result.changed;
        if (!result.aborted && !cache.complete) {
          cache.complete = true;
          changed = true;
        }
        // A cache dropped meanwhile belongs to records that were removed.
        if (changed && cacheRef.current === cache) void saveStayIndexCache(storageId, JSON.stringify(cache));
        if (result.aborted || controller.signal.aborted) return;
        // Today (and any record dated later) is detected again on every update,
        // but a sample arrives every 10 s: detecting it at most every 30 s
        // keeps the map responsive. Past days come from the cache refreshed
        // just above, so their results do not change.
        const sinceToday = Date.now() - todayDetectedAtRef.current;
        if (sinceToday >= STAY_INDEX_TODAY_INTERVAL_MS) {
          todayDetectedAtRef.current = Date.now();
          const openDays = [...new Set([today, ...dirty.map((entry) => entry.day).filter((day) => day > today)])];
          openStaysRef.current = (await Promise.all(openDays.map(async (day) => detectDayStays(await loadDayEvents(storageId, day), corrections)))).flat();
        } else if (!controller.signal.aborted) {
          catchUpTimer = window.setTimeout(() => setCatchUp((value) => value + 1), STAY_INDEX_TODAY_INTERVAL_MS - sinceToday);
        }
        if (!controller.signal.aborted) setState({ stays: allStays(cache, openStaysRef.current) });
      })().catch(() => {
        // Storage that cannot be read would otherwise leave the all-places
        // sheets spinning forever with no explanation.
        if (!controller.signal.aborted) setState((current) => ({ ...current, progress: undefined, error: true }));
      });
    }, cacheRef.current ? STAY_INDEX_DEBOUNCE_MS : 0);
    return () => { controller.abort(); window.clearTimeout(timer); window.clearTimeout(catchUpTimer); };
  }, [catchUp, epoch, revision, storageId]);
  return state;
}

// ---- Home -----------------------------------------------------------------

const SYNC_SESSION_EXPIRED = "再ログインが必要です";
const SYNC_RUNNING = "バックアップ中…";
// Why a sync stopped, in words that tell the user whether trying again helps.
const SYNC_STATUS_TEXT: Record<SyncFailure | "offline", string> = {
  rate_limited: "サーバーが混み合っています · 端末に保存済み",
  server: "サーバーのエラーが続いています · 端末に保存済み",
  permanent: "同期できない変更があります · 端末に保存済み",
  offline: "オフライン · 端末に保存済み",
};
const SYNC_STORAGE_FULL = "保存上限に達しました · 端末に保存済み";
/** Messages of work that is still running: they stay until its result replaces them. */
const READING_PHOTOS = "写真を読み込み中…";
const READING_JSON = "JSONを読み込み中…";
const DELETING_RECORDS = "記録を削除中…";
const CAPTURE_PREFERENCE_KEY = "remo:location-capture";

/** The last successful backup, or undefined when site data is blocked. */
function storedLastBackup(accountId: string): string | undefined {
  try {
    return localStorage.getItem(lastBackupKey(accountId)) ?? undefined;
  } catch {
    return undefined;
  }
}

function storedCapturePreference(): "on" | "off" | undefined {
  try {
    const value = localStorage.getItem(CAPTURE_PREFERENCE_KEY);
    return value === "on" || value === "off" ? value : undefined;
  } catch {
    return undefined;
  }
}

/** Shown before the browser's own permission prompt, so it does not appear without context. */
function LocationIntroDialog({ onStart, onLater }: { onStart: () => void; onLater: () => void }) {
  return <Dialog title={t("位置情報を記録しますか？")} onDismiss={onLater} actions={<>
    <button type="button" className="text-button" onClick={onLater}>{t("あとで")}</button>
    <button type="button" className="text-button" onClick={onStart}>{t("記録を始める")}</button>
  </>}>
    <p>{t("このタブを開いている間、現在地を記録して1日の移動と滞在を地図にまとめます。記録はこのブラウザに保存され、ログインしたときだけバックアップされます。")}</p>
    <p>{t("次にブラウザが位置情報の許可を確認します。記録は設定からいつでも停止できます。")}</p>
  </Dialog>;
}

/** The records in this browser belong to another account than the one that signed in. */
function OwnershipDialog({ email, onMerge, onReplace, onSignOut }: { email: string; onMerge: () => void; onReplace: () => void; onSignOut: () => void }) {
  const [confirmReplace, setConfirmReplace] = useState(false);
  if (confirmReplace) {
    return <ConfirmDeleteDialog title={t("このブラウザの記録を削除しますか？")} message={t("別のアカウントで使っていた記録をこのブラウザから削除し、ログインしたアカウントの記録を表示します。元のアカウントのバックアップは残ります。")} confirmLabel={t("削除して切り替える")} onDismiss={() => setConfirmReplace(false)} onConfirm={onReplace}/>;
  }
  // Escape or a tap outside must not sign the user out: only the buttons decide.
  return <Dialog title={t("別のアカウントの記録があります")} dismissable={false} onDismiss={onSignOut} actions={<>
    <button type="button" className="text-button" onClick={onSignOut}>{t("ログアウト")}</button>
    <button type="button" className="text-button danger" onClick={() => setConfirmReplace(true)}>{t("記録を削除して切り替える")}</button>
    <button type="button" className="text-button" onClick={onMerge}>{t("このアカウントに保存")}</button>
  </>}>
    <p>{t("このブラウザには、別のアカウントでバックアップしていた記録が残っています。{0} にログインしました。", email)}</p>
    <p>{t("「このアカウントに保存」を選ぶと、残っている記録をこのアカウントにもバックアップします。自分の記録でない場合は選ばないでください。")}</p>
  </Dialog>;
}

/** On a shared computer the records should not stay behind after signing out. */
function SignOutDialog({ unsaved, onDismiss, onSignOut }: { unsaved: number; onDismiss: () => void; onSignOut: (removeRecords: boolean) => void }) {
  return <Dialog icon="logout" title={t("ログアウトしますか？")} onDismiss={onDismiss} actions={<>
    <button type="button" className="text-button" onClick={onDismiss}>{t("キャンセル")}</button>
    <button type="button" className="text-button danger" onClick={() => onSignOut(true)}>{t("記録を削除してログアウト")}</button>
    <button type="button" className="text-button" onClick={() => onSignOut(false)}>{t("ログアウト")}</button>
  </>}>
    <p>{t("ログアウトしても、記録はこのブラウザに残り、誰でも見られます。共有のパソコンでは「記録を削除してログアウト」を選んでください。クラウドのバックアップは残ります。")}</p>
    {unsaved > 0 && <p className="dialog-strong">{t("まだバックアップされていない記録が{0}件あります。削除すると元に戻せません。", unsaved.toLocaleString("ja-JP"))}</p>}
  </Dialog>;
}

function Home({ user, notice, onLeave, onOpenAuth }: { user?: { id: string; email: string }; /** Shown once when the screen opens. */ notice?: string; /** Hands a message to the screen that follows the end of the session. */ onLeave: (notice: string) => void; onOpenAuth: () => void }) {
  const [storageId] = useState(() => localDeviceStorageId());
  const accountId = user?.id;
  const [lastBackupAt, setLastBackupAt] = useState<string>();
  const [syncState, setSyncState] = useState("バックアップ待ち");
  // Only the selected day is kept in memory; everything else is read from
  // IndexedDB when it is needed. `revision` changes whenever stored records do.
  const [dayRecords, setDayRecords] = useState<{ date: string; events: LifeEvent[] }>({ date: "", events: [] });
  const dayEvents = dayRecords.events;
  const [revision, setRevision] = useState(0);
  // Sleep is never stored locally: it is read from the cloud for the shown day.
  const [daySleep, setDaySleep] = useState<{ date: string; sessions: SleepSession[] }>();
  // Changes when a download ran (the head moved), so sleep is read again.
  const [pullRevision, setPullRevision] = useState(0);
  // Records the server refused: backed up is not the whole story while any remain.
  const [rejectedCount, setRejectedCount] = useState(0);
  const [eventCount, setEventCount] = useState(0);
  const [placeNames, setPlaceNames] = useState<Place[]>([]);
  const [corrections, setCorrections] = useState<Correction[]>([]);
  const [storage, setStorage] = useState<StorageUsage>();
  // Bumped when the stored stay index is deleted, so the hook drops its copy.
  const [stayIndexEpoch, setStayIndexEpoch] = useState(0);
  const stayIndex = useStayIndex(storageId, revision, stayIndexEpoch);
  const [selectedDate, setSelectedDate] = useState(() => dateKey(new Date()));
  // While a newly selected day loads, its old records must not be shown or
  // acted on under the new date.
  const dayLoading = selectedDate !== dayRecords.date;
  const [selected, setSelected] = useState<{ event: LifeEvent }>();
  const [nearbyEvents, setNearbyEvents] = useState<LifeEvent[]>([]);
  const [selectedPhotos, setSelectedPhotos] = useState<LifeEvent[]>();
  const [photoPreviews, setPhotoPreviews] = useState<Map<string, string>>(() => new Map());
  const [showSettings, setShowSettings] = useState(false);
  const [exportRange, setExportRange] = useState<ExportRange>(() => { const today = dateKey(new Date()); return { from: today, to: today }; });
  const [showExportDialog, setShowExportDialog] = useState(false);
  const [exporting, setExporting] = useState(false);
  const [confirmDeleteAll, setConfirmDeleteAll] = useState(false);
  const [showAccountDeletion, setShowAccountDeletion] = useState(false);
  const [showApiTokens, setShowApiTokens] = useState(false);
  const [accountChange, setAccountChange] = useState<"email" | "password">();
  const [signOutRequest, setSignOutRequest] = useState<{ unsaved: number }>();
  // Recording is opt-out, but the browser is only asked after the user chose to start.
  const [capturePreference, setCapturePreference] = useState(storedCapturePreference);
  const captureEnabled = capturePreference === "on";
  const [ownership, setOwnership] = useState<Ownership>();
  const [currentLocation, setCurrentLocation] = useState<CurrentLocation>();
  const [captureStatus, setCaptureStatus] = useState(CAPTURE_RUNNING_STATUS);
  const [photoStatus, setPhotoStatus] = useState(notice);
  const [storageStatus, setStorageStatus] = useState<string>();
  const captureModeRef = useRef<"normal" | "stationary">("normal");
  const locationHistoryRef = useRef<{ latitude: number; longitude: number; speedMps: number | null; accuracyMeters: number | null; receivedAt: number }[]>([]);
  const lastObservedLocationRef = useRef<{ latitude: number; longitude: number; speedMps: number | null; accuracyMeters: number | null; receivedAt: number } | undefined>(undefined);
  const lastAcceptedFixRef = useRef<{ timestamp: number; accuracyMeters: number } | undefined>(undefined);
  const lastLoggedRef = useRef<{ receivedAt: number; event: LifeEvent } | undefined>(undefined);
  /** The running sync: [done] settles when it has finished or stopped. */
  const runningSyncRef = useRef<{ controller: AbortController; done: Promise<void> } | undefined>(undefined);
  const syncPausedRef = useRef(false);
  // A change made during a sync sets this so its upload is not deferred to the
  // next periodic pass (up to five minutes).
  const syncAgainRef = useRef(false);
  const lastSyncAttemptRef = useRef<{ accountId: string; at: number } | undefined>(undefined);
  const lastPullAtRef = useRef<{ accountId: string; at: number } | undefined>(undefined);
  const photoPreviewsRef = useRef(photoPreviews);
  const channelRef = useRef<BroadcastChannel | undefined>(undefined);

  function saveCapturePreference(next: "on" | "off") {
    setCapturePreference(next);
    try {
      localStorage.setItem(CAPTURE_PREFERENCE_KEY, next);
    } catch {
      // The preference is non-essential; the capture state still updates in memory.
    }
  }

  useEffect(() => {
    setLastBackupAt(accountId ? storedLastBackup(accountId) : undefined);
    setSyncState(accountId ? "バックアップ待ち" : "端末に保存済み");
  }, [accountId]);

  useEffect(() => () => { photoPreviewsRef.current.forEach((url) => URL.revokeObjectURL(url)); }, []);

  // Other tabs of this browser share the storage: tell them when it changed
  // and reload when they did.
  useEffect(() => {
    let channel: BroadcastChannel;
    try { channel = new BroadcastChannel(`remo-timeline:${storageId}`); } catch { return; }
    channelRef.current = channel;
    channel.onmessage = ({ data }) => {
      // Another tab is about to empty the records or sign out.
      if (data === "stop-sync") runningSyncRef.current?.controller.abort();
      else setRevision((value) => value + 1);
    };
    return () => { channel.close(); channelRef.current = undefined; };
  }, [storageId]);

  /** Marks the stored records as changed: this tab reloads what it shows and other tabs are told. */
  const recordsChanged = useCallback(() => {
    setRevision((value) => value + 1);
    try { channelRef.current?.postMessage("changed"); } catch { /* single-tab browsers */ }
  }, []);
  // Retries a stay index that failed to read, without telling other tabs that
  // the records changed.
  const retryStayIndex = useCallback(() => setRevision((value) => value + 1), []);
  const resetStayIndex = useCallback(() => setStayIndexEpoch((value) => value + 1), []);

  /**
   * Runs a change to the stored records. When storage refuses the write,
   * recording stops rather than showing records that would be lost on reload.
   */
  const commit = useCallback(async (work: () => Promise<unknown>, fromCapture = false): Promise<boolean> => {
    try {
      await work();
      setStorageStatus(undefined);
      recordsChanged();
      return true;
    } catch {
      setStorageStatus(t("記録を保存できませんでした。保存容量がいっぱいの場合は、データを出力してから不要な記録を削除してください。"));
      if (fromCapture) {
        // Stopping is persisted too: otherwise a reload resumes recording
        // from the preference and fails to save again.
        saveCapturePreference("off");
        setCaptureStatus("保存できないため停止中");
      }
      return false;
    }
  }, [recordsChanged]);

  useEffect(() => {
    void requestPersistentStorage();
    void migratePhotoPreviews(storageId);
    void migrateLegacyTimeline(storageId).then(recordsChanged).catch(() => undefined);
  }, [recordsChanged, storageId]);

  useEffect(() => {
    if (!accountId) { setDaySleep({ date: selectedDate, sessions: [] }); return; }
    let cancelled = false;
    const { from, to } = dayRange(selectedDate);
    void fetchSleepSessions(from, to).then((sessions) => {
      if (!cancelled) setDaySleep({ date: selectedDate, sessions: sessions ?? [] });
    });
    return () => { cancelled = true; };
  // Local record changes do not affect sleep, which lives only in the cloud;
  // only a download (which may bring a night from another device) does.
  }, [accountId, pullRevision, selectedDate]);

  // The selected day.
  useEffect(() => {
    let cancelled = false;
    loadDayEvents(storageId, selectedDate).then((events) => {
      if (!cancelled) setDayRecords({ date: selectedDate, events });
    }).catch(() => {
      if (!cancelled) setStorageStatus(t("このブラウザでは記録を保存できません。プライベートブラウズやサイトデータのブロックを解除してください。"));
    });
    return () => { cancelled = true; };
  }, [revision, selectedDate, storageId]);

  useEffect(() => {
    let cancelled = false;
    void loadStoredPlaces(storageId).then((places) => { if (!cancelled) setPlaceNames(places); }).catch(() => undefined);
    void loadCorrections(storageId).then((loaded) => { if (!cancelled) setCorrections(loaded); }).catch(() => undefined);
    return () => { cancelled = true; };
  }, [revision, storageId]);

  useEffect(() => {
    if (!showSettings) return;
    void storageUsage().then(setStorage);
    void countEvents(storageId).then(setEventCount).catch(() => undefined);
  }, [revision, showSettings, storageId]);

  // Location samples near the photo being corrected: the suggestion reads the
  // track around the photo, which can cross midnight.
  const selectedPhoto = selected?.event.source === "photo" ? selected.event : undefined;
  const selectedPhotoTime = selectedPhoto?.startedAt;
  useEffect(() => {
    if (!selectedPhotoTime) { setNearbyEvents([]); return; }
    let cancelled = false;
    const time = Date.parse(selectedPhotoTime);
    const margin = PHOTO_LOCATION_SUGGESTION_WINDOW_MS * 4;
    void loadEventsInRange(storageId, time - margin, time + margin).then((events) => { if (!cancelled) setNearbyEvents(events); }).catch(() => undefined);
    return () => { cancelled = true; };
  }, [revision, selectedPhotoTime, storageId]);

  // Whose records these are. Records of another account are not uploaded
  // until the user says they should be.
  useEffect(() => {
    setOwnership(undefined);
    if (!accountId) return;
    let cancelled = false;
    void (async () => {
      let next = await ownershipFor(storageId, accountId);
      if (next === "unclaimed") {
        await claimRecords(storageId, accountId);
        next = "owned";
      }
      if (!cancelled) setOwnership(next);
    })().catch(() => undefined);
    return () => { cancelled = true; };
  }, [accountId, storageId]);

  // Previews are loaded only for the media on screen: the selected day and an
  // open photo list. Each record is tried once per account, including records
  // that have no preview (media never uploaded), so a new location sample does
  // not re-request every missing preview.
  const previewAttemptsRef = useRef<{ accountId?: string; ids: Set<string> }>({ ids: new Set() });
  const visiblePhotos = useMemo(() => {
    const visible = new Map<string, LifeEvent>();
    dayEvents.forEach((event) => { if (event.source === "photo") visible.set(event.id, event); });
    selectedPhotos?.forEach((event) => visible.set(event.id, event));
    return [...visible.values()];
  }, [dayEvents, selectedPhotos]);
  // A new location sample changes the day's records but not the photos on screen.
  const visiblePhotoKey = visiblePhotos.map((event) => `${event.id}:${event.mediaType ?? ""}`).join("|");
  const visiblePhotosRef = useRef(visiblePhotos);
  visiblePhotosRef.current = visiblePhotos;
  const previewAccountId = ownership === "owned" ? accountId : undefined;
  useEffect(() => {
    let cancelled = false;
    if (previewAttemptsRef.current.accountId !== previewAccountId) previewAttemptsRef.current = { accountId: previewAccountId, ids: new Set() };
    const attempted = previewAttemptsRef.current.ids;
    const visible = new Set(visiblePhotosRef.current.map((event) => event.id));
    // Previews of days that are no longer shown stay for a while, then their
    // URLs are freed; the ones on screen never are.
    if (trimPreviewUrls(photoPreviewsRef.current, visible, attempted)) setPhotoPreviews(new Map(photoPreviewsRef.current));
    const missing = visiblePhotosRef.current.filter((event) => !photoPreviewsRef.current.has(event.id) && !attempted.has(event.id));
    if (!missing.length) return;
    missing.forEach((event) => attempted.add(event.id));
    // Leaving the day stops its downloads instead of letting them finish unseen.
    const controller = new AbortController();
    const settled = new Set<string>();
    const publish = (loaded: { id: string; blob?: Blob }[]) => {
      if (cancelled) return;
      const next = new Map(photoPreviewsRef.current);
      loaded.forEach(({ id, blob }) => {
        settled.add(id);
        if (blob && !next.has(id)) next.set(id, URL.createObjectURL(blob));
      });
      trimPreviewUrls(next, visible, attempted);
      photoPreviewsRef.current = next;
      setPhotoPreviews(next);
    };
    void (async () => {
      const localIds = await listLocalPhotoPreviewIds(storageId);
      publish(await Promise.all(missing.filter((event) => localIds.has(event.id))
        .map(async (event) => ({ id: event.id, blob: await loadPhotoPreview(storageId, event.id) }))));
      // Videos upload their poster-frame preview too, so every record is looked up in the cloud.
      const remote = missing.filter((event) => !localIds.has(event.id));
      if (!previewAccountId) { publish(remote.map((event) => ({ id: event.id }))); return; }
      for (let index = 0; index < remote.length && !cancelled; index += REMOTE_PREVIEW_CONCURRENCY) {
        publish(await Promise.all(remote.slice(index, index + REMOTE_PREVIEW_CONCURRENCY)
          .map(async (event) => ({ id: event.id, blob: await loadRemotePhotoPreview(event.id, controller.signal).catch(() => undefined) }))));
      }
    })();
    return () => {
      cancelled = true;
      controller.abort();
      // Records not finished before cancellation are tried again next time.
      missing.forEach((event) => { if (!settled.has(event.id)) attempted.delete(event.id); });
    };
  }, [visiblePhotoKey, storageId, previewAccountId]);

  function forgetPreviews(ids: Iterable<string>) {
    for (const id of ids) {
      const url = photoPreviewsRef.current.get(id);
      if (url) URL.revokeObjectURL(url);
      photoPreviewsRef.current.delete(id);
      void deletePhotoPreview(storageId, id);
    }
    setPhotoPreviews(new Map(photoPreviewsRef.current));
  }

  const sessionEnded = useCallback(() => {
    // The session ended (expired, or signed out everywhere): say so instead
    // of looking offline, and let the session state catch up.
    setSyncState(SYNC_SESSION_EXPIRED);
    setPhotoStatus(t("ログインの有効期限が切れました。設定からもう一度ログインしてください"));
    authClient.$store.notify("$sessionSignal");
  }, []);

  const syncNow = useCallback(async (force = false) => {
    if (!accountId || ownership !== "owned") return;
    if (runningSyncRef.current || syncPausedRef.current) {
      if (force) syncAgainRef.current = true;
      return;
    }
    const now = Date.now();
    const lastAttempt = lastSyncAttemptRef.current;
    // A local change, "今すぐ" or the tab becoming visible syncs right away;
    // the periodic check does not repeat an attempt inside the same minute.
    if (!force && lastAttempt?.accountId === accountId && now - lastAttempt.at < 60_000) return;
    lastSyncAttemptRef.current = { accountId, at: now };
    const controller = new AbortController();
    let finish = () => {};
    runningSyncRef.current = { controller, done: new Promise((resolve) => { finish = resolve; }) };
    setSyncState(SYNC_RUNNING);
    let releaseLock = () => {};
    try {
      releaseLock = await holdSync(storageId, controller.signal);
      const lastPull = lastPullAtRef.current;
      const pull = force
        || lastPull?.accountId !== accountId
        || now - lastPull.at >= 2 * 60_000;
      const result = await synchronizeEvents(storageId, accountId, { pull, signal: controller.signal });
      // Places and corrections are only sent with a download: after a storage
      // limit the next pass downloads again, so they are retried and the status stays.
      if (result.storageFull) lastPullAtRef.current = undefined;
      else if (pull && result.online) lastPullAtRef.current = { accountId, at: Date.now() };
      // The day's sleep comes from the cloud: read it again only when another
      // device actually wrote something.
      if (result.pulled) setPullRevision((value) => value + 1);
      setRejectedCount(result.rejected);
      if (result.removedIds.length) forgetPreviews(result.removedIds);
      if (result.changed) recordsChanged();
      if (result.stopped) {
        // The records were removed, here or in another tab; the next pass starts over.
        lastPullAtRef.current = undefined;
        setSyncState("バックアップ待ち");
        return;
      }
      if (result.unauthorized) {
        sessionEnded();
        return;
      }
      let photoBackupPending = false;
      let storageFull = result.storageFull;
      if (result.online) {
        const localPhotos = await listLocalPhotoPreviewIds(storageId);
        const uploaded = await loadUploadedPhotos(accountId);
        // A record the server refused gets no preview either; it would only be
        // refused again.
        const rejectedRecords = await loadRejectedEventIds(storageId);
        const waiting = [...localPhotos].filter((id) => !uploaded.has(id) && !rejectedRecords.has(id));
        for (const id of waiting.slice(0, 20)) {
          if (controller.signal.aborted) break;
          const event = await loadEvent(storageId, id);
          // A preview without its record is never uploaded. Videos upload their
          // poster-frame preview (makeVideoThumbnail) just like photos.
          if (!event || event.source !== "photo") continue;
          const uploadedNow = await uploadPhotoPreview(storageId, id).catch((error: unknown) => {
            if (error instanceof UnauthorizedError) throw error;
            return "retry" as const;
          });
          if (uploadedNow === "uploaded") await rememberUploadedPhoto(accountId, id);
          else if (uploadedNow === "full") storageFull = true;
          else if (uploadedNow === "retry") {
            // The whole pass is worth retrying later (rate limit, server fault,
            // no connection); one record that cannot be uploaded is skipped.
            photoBackupPending = true;
            break;
          }
        }
        photoBackupPending ||= waiting.length > 20;
      }
      if (controller.signal.aborted) {
        setSyncState("バックアップ待ち");
      } else if (result.online && storageFull) {
        setSyncState(SYNC_STORAGE_FULL);
      } else if (result.online && result.pending === 0 && !photoBackupPending) {
        const completedAt = new Date().toISOString();
        try { localStorage.setItem(lastBackupKey(accountId), completedAt); } catch { /* shown in memory */ }
        setLastBackupAt(completedAt);
        setSyncState(result.rejected > 0 ? t("バックアップ済み（{0}件は送信できません）", result.rejected) : "バックアップ済み");
      } else {
        setSyncState(result.online ? "バックアップ待ち" : SYNC_STATUS_TEXT[result.failure ?? "offline"]);
      }
    } catch (error) {
      // The periodic and visibility-based retries handle temporary sync failures.
      if (error instanceof UnauthorizedError) {
        sessionEnded();
        return;
      }
      setSyncState(controller.signal.aborted ? "バックアップ待ち" : SYNC_STATUS_TEXT.offline);
    } finally {
      releaseLock();
      runningSyncRef.current = undefined;
      finish();
      // Run again for a change that arrived while this pass was uploading.
      if (syncAgainRef.current) {
        syncAgainRef.current = false;
        void syncNow(true);
      }
    }
  // forgetPreviews only touches refs and stable setters.
  // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [accountId, ownership, recordsChanged, sessionEnded, storageId]);

  /**
   * Runs [work] with no backup going on in any tab. A record still being
   * uploaded would otherwise reach the cloud after it was emptied and come
   * back from there.
   */
  async function withSyncPaused(work: () => Promise<void>) {
    syncPausedRef.current = true;
    let releaseLock = () => {};
    try {
      runningSyncRef.current?.controller.abort();
      await runningSyncRef.current?.done;
      const blocked = blockSync(storageId);
      try { channelRef.current?.postMessage("stop-sync"); } catch { /* the other tabs finish their pass */ }
      releaseLock = await blocked;
      await work();
    } finally {
      releaseLock();
      syncPausedRef.current = false;
      syncAgainRef.current = false;
    }
  }

  useEffect(() => {
    void syncNow();
    // Recording saves a sample every ten seconds; the backup is batched over
    // five minutes. A local change, the tab becoming visible and "今すぐ"
    // still sync right away.
    const timer = window.setInterval(() => { if (document.visibilityState === "visible") void syncNow(); }, 5 * 60_000);
    const refreshWhenVisible = () => { if (document.visibilityState === "visible") void syncNow(); };
    document.addEventListener("visibilitychange", refreshWhenVisible);
    return () => { window.clearInterval(timer); document.removeEventListener("visibilitychange", refreshWhenVisible); };
  }, [syncNow]);
  useEffect(() => {
    if (!captureEnabled) return;
    if (!navigator.geolocation) {
      setCaptureStatus("このブラウザでは位置情報を取得できません");
      return;
    }
    let cancelled = false;
    let sampleInFlight = false;
    let timer: number | undefined;

    const scheduleNext = (delayMs: number) => {
      if (cancelled) return;
      if (timer) window.clearTimeout(timer);
      timer = window.setTimeout(sample, delayMs);
    };

    const sample = () => {
      if (sampleInFlight || cancelled || document.visibilityState !== "visible") return;
      sampleInFlight = true;
      navigator.geolocation.getCurrentPosition(({ coords, timestamp }) => {
        if (cancelled) { sampleInFlight = false; return; }
        const now = Date.now();
        const receivedAt = performance.now();
        const accuracyMeters = Number.isFinite(coords.accuracy) && coords.accuracy >= 0 ? coords.accuracy : null;
        if (!Number.isFinite(coords.latitude) || !Number.isFinite(coords.longitude)
          || coords.latitude < -90 || coords.latitude > 90 || coords.longitude < -180 || coords.longitude > 180
          || coords.latitude === 0 && coords.longitude === 0 || accuracyMeters !== null && accuracyMeters > 500) {
          sampleInFlight = false;
          setCaptureStatus(LOCATION_UNAVAILABLE_STATUS);
          scheduleNext(captureModeRef.current === "stationary" ? STATIONARY_INTERVAL_SECONDS * 1000 : NORMAL_INTERVAL_SECONDS * 1000);
          return;
        }
        const fixTimestamp = Number.isFinite(timestamp) && timestamp > 0 ? timestamp : now;
        const lastFix = lastAcceptedFixRef.current;
        const sameFixWithBetterAccuracy = lastFix !== undefined && fixTimestamp === lastFix.timestamp
          && accuracyMeters !== null && accuracyMeters < lastFix.accuracyMeters;
        if (!sameFixWithBetterAccuracy && !isFreshFix(fixTimestamp, now, lastFix?.timestamp ?? 0)) {
          sampleInFlight = false;
          scheduleNext(captureModeRef.current === "stationary" ? STATIONARY_INTERVAL_SECONDS * 1000 : NORMAL_INTERVAL_SECONDS * 1000);
          return;
        }
        if (sameFixWithBetterAccuracy) {
          lastAcceptedFixRef.current = { timestamp: fixTimestamp, accuracyMeters: accuracyMeters! };
        } else {
          lastAcceptedFixRef.current = { timestamp: fixTimestamp, accuracyMeters: accuracyMeters ?? Number.POSITIVE_INFINITY };
        }
        const location = {
          latitude: coords.latitude,
          longitude: coords.longitude,
          ...(accuracyMeters !== null ? { accuracyMeters } : {}),
        };
        setCurrentLocation(location);

        const speed = Number.isFinite(coords.speed) && coords.speed !== null && coords.speed >= 0 ? coords.speed : null;
        const observed = {
          latitude: coords.latitude,
          longitude: coords.longitude,
          speedMps: speed,
          accuracyMeters,
          receivedAt,
        };
        const previous = lastObservedLocationRef.current;
        lastObservedLocationRef.current = sameFixWithBetterAccuracy ? previous : observed;

        if (!sameFixWithBetterAccuracy) locationHistoryRef.current.push(observed);
        const oldestAllowed = receivedAt - STATIONARY_HISTORY_WINDOW_MS;
        locationHistoryRef.current = locationHistoryRef.current.filter((item) => item.receivedAt >= oldestAllowed);

        const speedMoving = speed !== null && speed >= MOVEMENT_SPEED_MPS;
        const distanceMoving = previous ? distanceMeters(previous, observed) >= MOVEMENT_DISTANCE_M : false;
        const isMoving = speedMoving || distanceMoving;

        let nextMode = captureModeRef.current;
        if (isMoving) {
          if (captureModeRef.current === "stationary") {
            nextMode = "normal";
            captureModeRef.current = "normal";
          }
          locationHistoryRef.current = [observed];
          lastObservedLocationRef.current = observed;
        } else if (captureModeRef.current === "normal") {
          if (isStationary(locationHistoryRef.current, receivedAt)) {
            nextMode = "stationary";
            captureModeRef.current = "stationary";
          }
        }

        const lastLogged = lastLoggedRef.current;
        const intervalMs = (captureModeRef.current === "stationary" ? STATIONARY_INTERVAL_SECONDS : NORMAL_INTERVAL_SECONDS) * 1000;
        const decision = captureDecision({
          receivedAt,
          intervalMs,
          accuracyMeters,
          sameFixWithBetterAccuracy,
          last: lastLogged ? { receivedAt: lastLogged.receivedAt, accuracyMeters: lastLogged.event.accuracyMeters } : undefined,
        });
        if (!decision.log) {
          sampleInFlight = false;
          setCaptureStatus(CAPTURE_RUNNING_STATUS);
          scheduleNext(nextMode === "stationary" ? STATIONARY_INTERVAL_SECONDS * 1000 : NORMAL_INTERVAL_SECONDS * 1000);
          return;
        }
        const event: LifeEvent = {
          id: decision.reuseId && lastLogged ? lastLogged.event.id : crypto.randomUUID(),
          startedAt: new Date(fixTimestamp).toISOString(),
          ...location,
          photoCount: 0,
          source: "location",
          updatedAt: new Date().toISOString(),
        };
        // A new record starts the next interval from this sample; only an
        // accuracy improvement of the same record keeps its original time, so
        // the 2-second improvement window cannot extend indefinitely.
        lastLoggedRef.current = { receivedAt: decision.reuseId && lastLogged ? lastLogged.receivedAt : receivedAt, event };
        void commit(() => putLocalEvents(storageId, [event]), true);
        sampleInFlight = false;
        setCaptureStatus(CAPTURE_RUNNING_STATUS);
        scheduleNext(nextMode === "stationary" ? STATIONARY_INTERVAL_SECONDS * 1000 : NORMAL_INTERVAL_SECONDS * 1000);
      }, (error) => {
        sampleInFlight = false;
        // A timeout or a missing fix is not something the permission can change.
        if (!cancelled) setCaptureStatus(error.code === error.PERMISSION_DENIED ? "位置情報の権限を確認してください" : LOCATION_UNAVAILABLE_STATUS);
        scheduleNext(captureModeRef.current === "stationary" ? STATIONARY_INTERVAL_SECONDS * 1000 : NORMAL_INTERVAL_SECONDS * 1000);
      }, { enableHighAccuracy: false, maximumAge: 0, timeout: 15000 });
    };

    sample();
    const handleVisibilityChange = () => {
      if (document.visibilityState === "hidden") {
        if (timer) window.clearTimeout(timer);
        timer = undefined;
      } else {
        sample();
      }
    };
    document.addEventListener("visibilitychange", handleVisibilityChange);
    return () => {
      cancelled = true;
      if (timer) window.clearTimeout(timer);
      document.removeEventListener("visibilitychange", handleVisibilityChange);
    };
  }, [captureEnabled, commit, storageId]);

  useEffect(() => { if (!photoStatus || [READING_PHOTOS, READING_JSON, DELETING_RECORDS].includes(photoStatus)) return; const timer = window.setTimeout(() => setPhotoStatus(undefined), 4000); return () => window.clearTimeout(timer); }, [photoStatus]);

  function openExport(range: ExportRange = { from: selectedDate, to: selectedDate }) {
    setExportRange(range);
    setShowExportDialog(true);
  }

  async function exportSelectedRange() {
    setExporting(true);
    try {
      await downloadExport(storageId, exportRange);
      setShowExportDialog(false);
    } catch {
      setPhotoStatus(t("エクスポートに失敗しました"));
    } finally {
      setExporting(false);
    }
  }

  function stopCapture() {
    saveCapturePreference("off");
    setCaptureStatus("停止中");
    setCurrentLocation(undefined);
    captureModeRef.current = "normal";
    locationHistoryRef.current = [];
    lastObservedLocationRef.current = undefined;
    lastAcceptedFixRef.current = undefined;
    lastLoggedRef.current = undefined;
  }

  function toggleCapture() {
    if (captureEnabled) {
      stopCapture();
    } else {
      saveCapturePreference("on");
      setCaptureStatus(CAPTURE_RUNNING_STATUS);
    }
  }

  async function addPhotos(event: ChangeEvent<HTMLInputElement>) {
    const files = Array.from(event.target.files ?? []).filter((file) => file.type.startsWith("image/") || file.type.startsWith("video/"));
    if (!files.length) {
      event.target.value = "";
      setPhotoStatus(t("画像または動画を選択してください"));
      return;
    }
    setPhotoStatus(READING_PHOTOS);
    const added: string[] = [];
    try {
      const imported: LifeEvent[] = [];
      const addedPreviews = new Map<string, string>();
      // One file at a time: decoding many camera originals at once can exhaust memory.
      for (const file of files) {
        const id = crypto.randomUUID();
        const metadata = await readPhotoMetadata(file);
        const startedAt = metadata?.takenAt ?? (file.lastModified > 0 ? new Date(file.lastModified).toISOString() : new Date().toISOString());
        const photoLocation = metadata && hasUsableCoordinates(metadata) ? { latitude: metadata.latitude, longitude: metadata.longitude, locationSource: "exif" as const } : undefined;
        const thumbnail = await makePhotoThumbnail(file);
        imported.push({ id, startedAt, ...photoLocation, mediaType: file.type.startsWith("video/") ? "video" : "photo", photoCount: 1, source: "photo", updatedAt: new Date().toISOString() });
        // The thumbnail, not the original, is what stays on screen.
        addedPreviews.set(id, URL.createObjectURL(thumbnail));
        added.push(id);
        await savePhotoPreview(storageId, id, thumbnail);
      }
      // Previews may have been loaded while the files were decoded: add to the
      // latest map instead of overwriting those.
      const nextPreviews = new Map(photoPreviewsRef.current);
      addedPreviews.forEach((url, id) => nextPreviews.set(id, url));
      photoPreviewsRef.current = nextPreviews;
      setPhotoPreviews(nextPreviews);
      if (!await commit(() => putLocalEvents(storageId, imported))) throw new Error("storage");
      const latest = imported.reduce((current, item) => item.startedAt > current.startedAt ? item : current);
      setSelectedDate(dateKey(latest.startedAt));
      const importedPhotoCount = imported.filter((item) => item.mediaType !== "video").length;
      const importedVideoCount = imported.filter((item) => item.mediaType === "video").length;
      setPhotoStatus(t("{0}を追加しました", mediaSummary(importedPhotoCount, importedVideoCount)));
      void syncNow(true);
    } catch {
      forgetPreviews(added);
      setPhotoStatus(t("写真を読み込めませんでした"));
    }
    event.target.value = "";
  }

  async function remove(event: LifeEvent) {
    setSelected(undefined);
    if (!await commit(() => deleteLocalEvents(storageId, [event.id]))) return;
    forgetPreviews([event.id]);
    setPhotoStatus(t("記録を削除しました"));
    void syncNow(true);
  }

  async function updateEvent(updated: LifeEvent) {
    setSelected({ event: updated });
    if (await commit(() => putLocalEvents(storageId, [updated]))) void syncNow(true);
  }

  async function savePlaces(places: Place[]) {
    const saved = await commit(async () => { for (const place of places) await putLocalPlace(storageId, place); });
    if (saved) void syncNow(true);
    return saved;
  }

  async function renamePlace(coordinate: MapCoordinate, current: Place | undefined, name: string) {
    // Renaming keeps the place's radius and anchors; removing the name deletes the place.
    const place: Place = current
      ? name === ""
        ? { id: current.id, name: "", latitude: current.latitude, longitude: current.longitude, updatedAt: Date.now(), deleted: true }
        : { ...current, name, updatedAt: Date.now() }
      : { id: crypto.randomUUID(), name, latitude: coordinate.latitude, longitude: coordinate.longitude, updatedAt: Date.now(), deleted: name === "" };
    await savePlaces([place]);
  }

  /** Adds a nearby place's stays to [target]: a named place goes into it, an unnamed one becomes an anchor. */
  async function mergePlace(target: Place, candidate: MergeCandidate) {
    const now = Date.now();
    const added = candidate.place
      ? placeAnchors(candidate.place)
      : [{ latitude: candidate.latitude, longitude: candidate.longitude, radiusMeters: DEFAULT_PLACE_RADIUS_METERS }];
    const anchors = [...(target.anchors ?? []), ...added];
    const dropped = anchors.length - MAX_PLACE_ANCHORS;
    const saved = await savePlaces([
      { ...target, anchors: anchors.slice(0, MAX_PLACE_ANCHORS), updatedAt: now },
      ...(candidate.place ? [{ id: candidate.place.id, name: "", latitude: candidate.place.latitude, longitude: candidate.place.longitude, mergedInto: target.id, updatedAt: now, deleted: true }] : []),
    ]);
    if (saved && dropped > 0) setPhotoStatus(t("地点は{0}か所までのため、{1}か所をまとめられませんでした", MAX_PLACE_ANCHORS, dropped));
  }

  async function addCorrections(added: Correction[]) {
    if (!added.length) return;
    if (await commit(() => putLocalCorrections(storageId, added))) void syncNow(true);
  }

  async function undoCorrection(correction: Correction) {
    if (await commit(() => putLocalCorrections(storageId, [{ ...correction, deleted: true }]))) void syncNow(true);
  }

  async function importFile(input: ChangeEvent<HTMLInputElement>) {
    const file = input.target.files?.[0];
    input.target.value = "";
    if (!file) return;
    setPhotoStatus(READING_JSON);
    try {
      const imported = await readImport(file);
      const extras = await readImportExtras(file);
      if (!await commit(async () => { await storeImported(storageId, imported); await storeImportExtras(storageId, extras); })) { setPhotoStatus(undefined); return; }
      const latest = imported.reduce<LifeEvent | undefined>((current, item) => !current || item.startedAt > current.startedAt ? item : current, undefined);
      if (latest) setSelectedDate(dateKey(latest.startedAt));
      setPhotoStatus(t("{0}件の記録を読み込みました", imported.length));
      void syncNow(true);
    } catch (error) {
      setPhotoStatus(error instanceof Error ? error.message : t("インポートに失敗しました"));
    }
  }

  /** Removes everything this browser holds: records, previews and the derived stay index. */
  async function clearLocalRecords() {
    await clearEvents(storageId);
    await deleteAllPhotoPreviews(storageId);
    await deleteStayIndexCache(storageId);
    resetStayIndex();
    photoPreviewsRef.current.forEach((url) => URL.revokeObjectURL(url));
    photoPreviewsRef.current.clear();
    setPhotoPreviews(new Map());
    recordsChanged();
  }

  async function removeAll() {
    setPhotoStatus(DELETING_RECORDS);
    if (accountId && ownership === "owned") {
      try { await deleteAllCloudData(); } catch { setPhotoStatus(t("クラウドに接続できないため削除できませんでした")); return; }
    }
    // Recording stops with the deletion, as on Android and iOS: otherwise the
    // next sample would start a new timeline seconds after everything was removed.
    stopCapture();
    try {
      await clearLocalRecords();
      setStorageStatus(undefined);
      setPhotoStatus(t("すべての記録を削除し、位置情報の記録を停止しました"));
    } catch {
      setPhotoStatus(t("記録を削除できませんでした"));
    }
  }

  async function requestSignOut() {
    setSignOutRequest({ unsaved: await countUnsavedEvents(storageId).catch(() => 0) });
  }

  /**
   * Ends the session first: records removed while the account stays signed in
   * would be downloaded again by the next backup.
   */
  async function signOut(removeRecords: boolean) {
    setSignOutRequest(undefined);
    // The session signal replaces this screen, so it waits for the removal.
    const ended = await authClient.signOut({ fetchOptions: { disableSignal: true } }).then(({ error }) => !error, () => false);
    if (!ended) {
      setPhotoStatus(t("ログアウトできませんでした。通信環境を確認してください"));
      return;
    }
    if (removeRecords) {
      stopCapture();
      onLeave(await clearLocalRecords().then(
        () => t("このブラウザの記録を削除してログアウトしました"),
        () => t("ログアウトしましたが、このブラウザの記録を削除できませんでした"),
      ));
    }
    authClient.$store.notify("$sessionSignal");
  }

  async function resolveOwnership(mode: "merge" | "replace") {
    if (!accountId) return;
    try {
      if (mode === "replace") {
        await replaceRecords(storageId, accountId);
        await deleteAllPhotoPreviews(storageId);
        await deleteStayIndexCache(storageId);
        resetStayIndex();
        photoPreviewsRef.current.forEach((url) => URL.revokeObjectURL(url));
        photoPreviewsRef.current.clear();
        setPhotoPreviews(new Map());
        recordsChanged();
      } else {
        await claimRecords(storageId, accountId);
      }
      setOwnership("owned");
    } catch {
      // The dialog stays open so the user can try again, but a silent no-op
      // would look like the button is broken.
      setStorageStatus(t("このブラウザの記録を切り替えられませんでした。保存容量を確認してください"));
    }
  }

  const syncAfterOwnershipRef = useRef(false);
  useEffect(() => {
    // The first backup right after the user decided whose records these are.
    if (ownership === "owned" && syncAfterOwnershipRef.current) { syncAfterOwnershipRef.current = false; void syncNow(true); }
  }, [ownership, syncNow]);

  const captureIssue = captureStatus !== CAPTURE_RUNNING_STATUS && captureStatus !== "停止中" ? t(captureStatus) : undefined;
  const closeSettings = useCallback(() => setShowSettings(false), []);
  // Settings replace the home screen, so the button that opened them is a new one.
  const settingsShownRef = useRef(false);
  useEffect(() => {
    if (settingsShownRef.current && !showSettings && document.activeElement === document.body) document.getElementById("open-settings")?.focus();
    settingsShownRef.current = showSettings;
  }, [showSettings]);
  const closePhotos = useCallback(() => setSelectedPhotos(undefined), []);
  const sessionExpired = syncState === SYNC_SESSION_EXPIRED;

  return <div className="app">
    {showSettings
      ? <SettingsScreen
        user={user}
        captureEnabled={captureEnabled}
        captureIssue={captureIssue}
        syncState={t(syncState)}
        rejectedCount={rejectedCount}
        lastBackupAt={lastBackupAt}
        eventCount={eventCount}
        storage={storage}
        onBack={closeSettings}
        onToggleCapture={toggleCapture}
        onAddPhotos={(event) => { setShowSettings(false); void addPhotos(event); }}
        onExport={() => openExport()}
        onImport={(event) => { setShowSettings(false); void importFile(event); }}
        onDeleteAll={() => setConfirmDeleteAll(true)}
        onBackup={() => void syncNow(true)}
        onOpenAuth={onOpenAuth}
        onSignOut={() => void requestSignOut()}
        onDeleteAccount={() => setShowAccountDeletion(true)}
        onChangeEmail={() => setAccountChange("email")}
        onChangePassword={() => setAccountChange("password")}
        onOpenApiTokens={() => setShowApiTokens(true)}
      />
      : <TimelineHome storageId={storageId} revision={revision} dayEvents={dayLoading ? [] : dayEvents} sleep={dayLoading ? [] : (daySleep?.date === dayRecords.date ? daySleep.sessions : [])} loadedDate={dayRecords.date} loading={dayLoading} stayIndex={stayIndex} placeNames={placeNames} previews={photoPreviews} selectedDate={selectedDate} currentLocation={currentLocation} autoCapture={captureEnabled} captureIssue={captureIssue} onStartCapture={toggleCapture} onDateChange={setSelectedDate} onSelectPhotos={(photos) => { setSelected(undefined); setSelectedPhotos(photos); }} onOpenSettings={() => setShowSettings(true)} onRetryIndex={retryStayIndex} onRenamePlace={(place, current, name) => void renamePlace(place, current, name)} corrections={corrections} onSavePlace={(place) => void savePlaces([place])} onMergePlace={(target, candidate) => void mergePlace(target, candidate)} onAddCorrections={(added) => void addCorrections(added)} onUndoCorrection={(correction) => void undoCorrection(correction)}/>}
    <div className="snackbar-host">
      <div role="alert">{storageStatus && <div className="snackbar">{t(storageStatus)}</div>}</div>
      <div role="status">{photoStatus && <div className="snackbar">{t(photoStatus)}</div>}</div>
    </div>
    {selectedPhotos && <PhotoListSheet photos={selectedPhotos} previews={photoPreviews} signedIn={previewAccountId !== undefined && !sessionExpired} onClose={closePhotos} onEditLocation={(photo) => {
      setSelectedPhotos(undefined);
      // The list shows display-only auto-placed coordinates; editing must use
      // the stored record so an inferred position is never saved as EXIF.
      setSelected({ event: dayEvents.find((event) => event.id === photo.id) ?? photo });
    }}/>}
    {selected && (selected.event.source === "photo"
      ? <PhotoLocationScreen event={selected.event} events={nearbyEvents} onClose={() => setSelected(undefined)} onDelete={() => void remove(selected.event)} onUpdate={(updated) => void updateEvent(updated)}/>
      : <LocationRecordDialog event={selected.event} onClose={() => setSelected(undefined)} onDelete={() => void remove(selected.event)}/>)}
    {showExportDialog && <ExportRangeDialog storageId={storageId} range={exportRange} exporting={exporting} onChange={setExportRange} onClose={() => setShowExportDialog(false)} onExport={() => void exportSelectedRange()}/>}
    {confirmDeleteAll && <ConfirmDeleteDialog title={t("すべての記録を削除しますか？")} message={accountId && ownership === "owned" ? t("このブラウザとクラウドのバックアップから、位置と写真の記録をすべて削除し、位置情報の記録を停止します。他の端末に保存されている記録は、その端末に残ります。この操作は元に戻せません。") : t("このブラウザから、位置と写真の記録をすべて削除し、位置情報の記録を停止します。この操作は元に戻せません。")} confirmLabel={t("すべて削除")} onDismiss={() => setConfirmDeleteAll(false)} onConfirm={() => void withSyncPaused(removeAll)}/>}
    {showApiTokens && accountId && <ApiTokenDialog onDismiss={() => setShowApiTokens(false)} onUnauthorized={() => { setShowApiTokens(false); setSyncState(SYNC_SESSION_EXPIRED); }}/>}
    {accountChange === "email" && user && <EmailChangeDialog email={user.email} onDismiss={() => setAccountChange(undefined)} onUnauthorized={() => { setAccountChange(undefined); sessionEnded(); }}/>}
    {accountChange === "password" && user && <PasswordChangeDialog email={user.email} onDismiss={() => setAccountChange(undefined)} onUnauthorized={() => { setAccountChange(undefined); sessionEnded(); }}/>}
    {showAccountDeletion && accountId && <AccountDeletionDialog onDismiss={() => setShowAccountDeletion(false)} onDeleted={() => {
      // The backup no longer exists: the records here count as not backed up,
      // so a later account receives all of them.
      setShowAccountDeletion(false);
      onLeave(t("アカウントとクラウドのバックアップを削除しました"));
      void forgetAccount(storageId, accountId).catch(() => undefined).then(() => authClient.$store.notify("$sessionSignal"));
    }}/>}
    {signOutRequest && <SignOutDialog unsaved={signOutRequest.unsaved} onDismiss={() => setSignOutRequest(undefined)} onSignOut={(removeRecords) => void withSyncPaused(() => signOut(removeRecords))}/>}
    {user && ownership === "other" && <OwnershipDialog
      email={user.email}
      onMerge={() => { syncAfterOwnershipRef.current = true; void resolveOwnership("merge"); }}
      onReplace={() => { syncAfterOwnershipRef.current = true; void resolveOwnership("replace"); }}
      onSignOut={() => void signOut(false)}
    />}
    {capturePreference === undefined && <LocationIntroDialog
      onStart={() => { saveCapturePreference("on"); setCaptureStatus(CAPTURE_RUNNING_STATUS); }}
      onLater={() => saveCapturePreference("off")}
    />}
  </div>;
}

/** Better Auth adds `error` to the address when the link was not valid. */
function emailChangeResult(): "done" | "failed" | undefined {
  const query = new URLSearchParams(window.location.search);
  if (!query.has("email-change")) return undefined;
  return query.has("error") ? "failed" : "done";
}

export function App() {
  const { data: session, isPending } = authClient.useSession();
  const [showAuth, setShowAuth] = useState(false);
  const [notice, setNotice] = useState<string>();
  // Show the loading screen only until the first session result. Better Auth
  // reports isPending again on every refetch (window focus, reconnect, another
  // tab), and returning the loading screen then would unmount the screen the
  // user is on and lose its state.
  const [ready, setReady] = useState(false);
  useEffect(() => {
    if (!isPending) setReady(true);
  }, [isPending]);
  useEffect(() => {
    if (!session) return;
    setShowAuth(false);
    setNotice(undefined);
  }, [session]);
  const closeAuth = useCallback(() => setShowAuth(false), []);
  // Draws every screen again in the new language.
  useLanguage();
  const userId = session?.user.id;
  useEffect(() => {
    if (!userId) return;
    // The settings may have changed on another device meanwhile.
    const sync = () => { if (document.visibilityState === "visible") void syncPreferences(userId).catch(() => undefined); };
    sync();
    document.addEventListener("visibilitychange", sync);
    return () => document.removeEventListener("visibilitychange", sync);
  }, [userId]);
  // The link in an email change mail ends here.
  const [emailChange, setEmailChange] = useState(emailChangeResult);
  useEffect(() => {
    if (emailChange) window.history.replaceState(null, "", window.location.pathname);
  }, [emailChange]);
  if (!ready) return <main className="loading-screen"><Spinner size={32}/></main>;
  // Auth sits on top so closing it returns to the same screen and day.
  return <>
    <Home key={session?.user.id ?? "device"} user={session ? { id: session.user.id, email: session.user.email } : undefined} notice={session ? undefined : notice} onLeave={setNotice} onOpenAuth={() => setShowAuth(true)}/>
    {showAuth && !session && <AuthScreen onClose={closeAuth}/>}
    {emailChange && <EmailChangedDialog result={emailChange} onDismiss={() => setEmailChange(undefined)}/>}
  </>;
}
