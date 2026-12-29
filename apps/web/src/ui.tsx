import { CSSProperties, InputHTMLAttributes, ReactNode, useEffect, useId, useLayoutEffect, useRef } from "react";
import { focusableIn, type FocusMark, markFocus, restoreFocus, topModal } from "./focus";
import { ICON_PATHS, IconName } from "./icons";
import { currentLanguage, t } from "./i18n";

// Shared building blocks mirroring apps/android UiComponents.kt / RemoTheme.kt.

// Overlays stack (settings → sheet → viewer → dialog); Escape closes only the topmost one.
const escapeStack: { current: () => void }[] = [];
if (typeof window !== "undefined") {
  window.addEventListener("keydown", (event) => {
    if (event.key !== "Escape" || !escapeStack.length) return;
    // Escape during IME composition cancels the conversion, not the overlay.
    if (event.isComposing || event.keyCode === 229 || event.defaultPrevented) return;
    event.preventDefault();
    escapeStack[escapeStack.length - 1].current();
  });
}

export function useEscape(onEscape: () => void) {
  const handler = useRef(onEscape);
  handler.current = onEscape;
  useEffect(() => {
    const entry = { current: () => handler.current() };
    escapeStack.push(entry);
    return () => {
      const index = escapeStack.indexOf(entry);
      if (index >= 0) escapeStack.splice(index, 1);
    };
  }, []);
}

/** What the surfaces closing right now were opened from, for one that takes their place. */
let openers: FocusMark[] = [];

/**
 * Keeps keyboard focus inside a modal surface while it is open: focus moves
 * into it, Tab cycles within it, and focus returns to where it was on close.
 */
export function useModalFocus<T extends HTMLElement>() {
  const ref = useRef<T>(null);
  // Before the browser or keepFocus() sees the closed surface gone.
  useLayoutEffect(() => {
    const container = ref.current;
    if (!container) return;
    const previous = document.activeElement instanceof HTMLElement && document.activeElement !== document.body
      ? markFocus(document.activeElement)
      : openers.find((opener) => opener.element.isConnected);
    if (!container.contains(document.activeElement)) (focusableIn(container)[0] ?? container).focus();
    const onKeyDown = (event: KeyboardEvent) => {
      // Only the topmost modal handles Tab.
      if (event.key !== "Tab" || topModal() !== container) return;
      const items = focusableIn(container);
      if (!items.length) { event.preventDefault(); return; }
      const first = items[0];
      const last = items[items.length - 1];
      const active = document.activeElement;
      if (!container.contains(active)) { event.preventDefault(); first.focus(); }
      else if (event.shiftKey && (active === first || active === container)) { event.preventDefault(); last.focus(); }
      else if (!event.shiftKey && active === last) { event.preventDefault(); first.focus(); }
    };
    document.addEventListener("keydown", onKeyDown);
    return () => {
      document.removeEventListener("keydown", onKeyDown);
      if (!previous) return;
      openers.push(previous);
      queueMicrotask(() => { openers = []; });
      const active = document.activeElement;
      if (!active || active === document.body || container.contains(active)) restoreFocus(previous);
    };
  }, []);
  return ref;
}

export const prefersReducedMotion = () => window.matchMedia("(prefers-reduced-motion: reduce)").matches;

let announcer: HTMLElement | undefined;
if (typeof document !== "undefined") {
  // A live region is only read when it was on the page before its text changes.
  announcer = document.createElement("div");
  announcer.className = "sr-only";
  announcer.setAttribute("role", "status");
  document.body.append(announcer);
}

/** Has a screen reader say [text] without moving the focus. */
export function announce(text: string) {
  if (!announcer) return;
  // The same text twice in a row would not count as a change.
  announcer.textContent = announcer.textContent === text ? `${text}\u00a0` : text;
}

export function Icon({ name, size = 24, className, style }: { name: IconName; size?: number; className?: string; style?: CSSProperties }) {
  return <svg className={className} style={style} width={size} height={size} viewBox="0 0 24 24" fill="currentColor" aria-hidden="true"><path d={ICON_PATHS[name]}/></svg>;
}

export type BadgeTone = "green" | "teal" | "amber" | "indigo" | "neutral";

/** Circular tinted badge used for timeline kinds, settings and empty states. */
export function IconBadge({ name, tone, size = 32, iconSize = 18 }: { name: IconName; tone: BadgeTone; size?: number; iconSize?: number }) {
  return <span className={`icon-badge tone-${tone}`} style={{ width: size, height: size }}><Icon name={name} size={iconSize}/></span>;
}

/**
 * A stay's or place's number in the list, drawn like an IconBadge. The map
 * draws the same number on the matching circle, so the two can be read together.
 */
export function NumberBadge({ value, size = 32 }: { value: number; size?: number }) {
  return <span className="icon-badge tone-green number-badge" style={{ width: size, height: size }} aria-hidden="true">{value}</span>;
}

export function IconButton({ icon, label, onClick, disabled, className = "", iconSize = 24 }: { icon: IconName; label: string; onClick?: () => void; disabled?: boolean; className?: string; iconSize?: number }) {
  return <button type="button" className={`icon-button ${className}`} onClick={onClick} disabled={disabled} aria-label={label} title={label}><Icon name={icon} size={iconSize}/></button>;
}

/** The launcher mark from apps/android ic_launcher_foreground.xml. */
export function AppMark({ size = 28 }: { size?: number }) {
  const gradientId = useId();
  return <svg width={size} height={size} viewBox="17 14 74 74" aria-hidden="true">
    <defs><linearGradient id={gradientId} x1="25" y1="23" x2="84" y2="84" gradientUnits="userSpaceOnUse"><stop offset="0" stopColor="#43F2A5"/><stop offset=".3" stopColor="#2CE9A9"/><stop offset=".57" stopColor="#10D5C3"/><stop offset=".8" stopColor="#0BC8DD"/><stop offset="1" stopColor="#0AA9B9"/></linearGradient></defs>
    <path fill={`url(#${gradientId})`} fillRule="evenodd" d="M54,17C64,17 71,23 76,33C81,43 84,53 84,59C84,68 78,73 70,77C61,81 50,84 42,84C34,84 27,80 23,74C19,68 20,59 24,51C28,42 31,32 36,25C41,18 47,17 54,17ZM54,37C58.6,37 61.82,39.74 64.12,44.34C66.42,49 67.8,53.54 67.8,56.3C67.8,60.44 65.04,62.74 61.36,64.58C57.22,66.42 52.16,67.8 48.48,67.8C44.8,67.8 41.58,65.96 39.74,63.2C37.9,60.44 38.36,56.3 40.2,52.62C42.04,48.48 43.42,43.88 45.72,40.66C48.02,37.44 50.78,37 54,37Z"/>
  </svg>;
}

export function Spinner({ size = 24, light = false }: { size?: number; light?: boolean }) {
  return <span className={`spinner${light ? " light" : ""}`} style={{ width: size, height: size }} role="progressbar" aria-label={t("読み込み中")}/>;
}

/** 36×4 grab bar with 10/6px breathing room. */
export function SheetHandle() {
  return <span className="sheet-grabber" aria-hidden="true"><span/></span>;
}

export function Switch({ checked, onChange, label }: { checked: boolean; onChange: () => void; label: string }) {
  return <button type="button" role="switch" aria-checked={checked} aria-label={label} className={`switch${checked ? " checked" : ""}`} onClick={(event) => { event.stopPropagation(); onChange(); }}><span/></button>;
}

/**
 * A segmented radio group. Arrow keys move the selection and the focus, Home
 * and End jump to the ends, and only the selected item is in the page's tab order.
 */
export function SegmentedControl<T extends string>({ label, value, options, onChange, className = "segmented" }: { label: string; value: T; options: readonly { value: T; label: ReactNode }[]; onChange: (value: T) => void; className?: string }) {
  const refs = useRef<Array<HTMLButtonElement | null>>([]);
  const activeIndex = options.findIndex((option) => option.value === value);
  // A value outside the options still leaves one item reachable by Tab.
  const tabStop = activeIndex < 0 ? 0 : activeIndex;
  const select = (index: number) => {
    const next = ((index % options.length) + options.length) % options.length;
    onChange(options[next].value);
    refs.current[next]?.focus();
  };
  return <div className={className} role="radiogroup" aria-label={label}>
    {options.map((option, index) => <button
      key={option.value}
      ref={(element) => { refs.current[index] = element; }}
      type="button"
      role="radio"
      aria-checked={option.value === value}
      tabIndex={index === tabStop ? 0 : -1}
      className={option.value === value ? "active" : ""}
      onClick={() => onChange(option.value)}
      onKeyDown={(event) => {
        if (event.key === "ArrowLeft" || event.key === "ArrowUp") { event.preventDefault(); select(index - 1); }
        else if (event.key === "ArrowRight" || event.key === "ArrowDown") { event.preventDefault(); select(index + 1); }
        else if (event.key === "Home") { event.preventDefault(); select(0); }
        else if (event.key === "End") { event.preventDefault(); select(options.length - 1); }
      }}
    >{option.label}</button>)}
  </div>;
}

/** Material 3 outlined text field with a floating label. */
export function TextField({ label, leading, trailing, supporting, error, className = "", ...input }: InputHTMLAttributes<HTMLInputElement> & { label: string; leading?: IconName; trailing?: ReactNode; supporting?: string; error?: string }) {
  const id = useId();
  const messageId = `${id}-message`;
  const message = error ?? supporting;
  return <div className={`text-field${error ? " invalid" : ""}${leading ? " has-leading" : ""} ${className}`}>
    <div className="text-field-box">
      {leading && <Icon name={leading} className="text-field-leading"/>}
      <input id={id} placeholder=" " aria-invalid={Boolean(error)} aria-describedby={message ? messageId : undefined} {...input}/>
      <label htmlFor={id}>{label}</label>
      {trailing}
    </div>
    {message && <p id={messageId} className="text-field-supporting" role={error ? "alert" : undefined}>{message}</p>}
  </div>;
}

/** Material 3 AlertDialog: 28px corners, optional icon, text actions. */
export function Dialog({ icon, iconTone = "neutral", title, children, actions, onDismiss, dismissable = true }: { icon?: IconName; iconTone?: "danger" | "neutral"; title: string; children?: ReactNode; actions: ReactNode; onDismiss: () => void; /** False when only the actions may close it (content that cannot be shown again). */ dismissable?: boolean }) {
  const cardRef = useModalFocus<HTMLElement>();
  const id = useId();
  useEscape(dismissable ? onDismiss : () => undefined);
  // A message is read when the dialog opens; a form or a list is left to be explored.
  useEffect(() => {
    const text = document.getElementById(`${id}-text`);
    if (text && !focusableIn(text).length) cardRef.current?.setAttribute("aria-describedby", text.id);
  }, [cardRef, id]);
  return <div className="scrim dialog-scrim" onMouseDown={(event) => { if (dismissable && event.target === event.currentTarget) onDismiss(); }}>
    <section ref={cardRef} data-modal tabIndex={-1} className={`alert-dialog${icon ? " with-icon" : ""}`} role="dialog" aria-modal="true" aria-labelledby={`${id}-title`}>
      {icon && <Icon name={icon} className={`alert-dialog-icon ${iconTone}`}/>}
      <h2 id={`${id}-title`}>{title}</h2>
      {children && <div id={`${id}-text`} className="alert-dialog-text">{children}</div>}
      <div className="alert-dialog-actions">{actions}</div>
    </section>
  </div>;
}

export function ConfirmDeleteDialog({ title, message, confirmLabel = t("削除する"), onDismiss, onConfirm }: { title: string; message: string; confirmLabel?: string; onDismiss: () => void; onConfirm: () => void }) {
  return <Dialog icon="deleteOutline" iconTone="danger" title={title} onDismiss={onDismiss} actions={<>
    <button type="button" className="text-button" onClick={onDismiss}>{t("キャンセル")}</button>
    <button type="button" className="text-button danger" onClick={() => { onDismiss(); onConfirm(); }}>{confirmLabel}</button>
  </>}><p>{message}</p></Dialog>;
}

// ---- Formatting (UiComponents.kt) -----------------------------------------

const WEEKDAYS = ["日", "月", "火", "水", "木", "金", "土"];
/** 0 is Sunday. */
export const weekdayLabel = (day: number) => t(WEEKDAYS[day]);
const pad = (value: number) => String(value).padStart(2, "0");
const toDate = (value: string | Date) => typeof value === "string" ? new Date(value) : value;
export const dayDate = (key: string) => new Date(`${key}T12:00:00`);

const inEnglish = (date: Date, options: Intl.DateTimeFormatOptions) => date.toLocaleDateString("en-US", options);

/** "9月1日（火）" or "Tue, Sep 1" */
export function formatDayTitle(value: string | Date) {
  const date = toDate(value);
  return currentLanguage() === "en"
    ? inEnglish(date, { weekday: "short", month: "short", day: "numeric" })
    : `${date.getMonth() + 1}月${date.getDate()}日（${WEEKDAYS[date.getDay()]}）`;
}
/** "2026年9月1日（火）" or "Tue, Sep 1, 2026" */
export function formatDate(value: string | Date) {
  const date = toDate(value);
  return currentLanguage() === "en"
    ? inEnglish(date, { weekday: "short", month: "short", day: "numeric", year: "numeric" })
    : `${date.getFullYear()}年${formatDayTitle(date)}`;
}
export function formatTime(value: string | Date) { const date = toDate(value); return `${pad(date.getHours())}:${pad(date.getMinutes())}`; }
/** "9月1日（火） 08:31" or "Tue, Sep 1 08:31" */
export function formatDayTime(value: string | Date) { return `${formatDayTitle(value)} ${formatTime(value)}`; }
/** "9月1日 08:31" or "Sep 1 08:31" */
export function formatBackupTime(value: string | Date) {
  const date = toDate(value);
  const day = currentLanguage() === "en" ? inEnglish(date, { month: "short", day: "numeric" }) : `${date.getMonth() + 1}月${date.getDate()}日`;
  return `${day} ${formatTime(date)}`;
}

export function activityDurationLabel(durationMs: number) {
  if (durationMs < 60_000) return t("1分未満");
  const minutes = Math.floor(durationMs / 60_000);
  const hours = Math.floor(minutes / 60);
  const remainder = minutes % 60;
  return hours ? remainder ? t("{0}時間{1}分", hours, remainder) : t("{0}時間", hours) : t("{0}分", minutes);
}

export function elapsedStayLabel(durationMs: number) {
  const minutes = Math.max(1, Math.round(durationMs / 60_000));
  const hours = Math.floor(minutes / 60);
  const remainder = minutes % 60;
  return hours ? remainder ? t("{0}時間{1}分", hours, remainder) : t("{0}時間", hours) : t("{0}分", minutes);
}

export function formatDistance(distance?: number) {
  if (distance === undefined || !Number.isFinite(distance)) return t("距離不明");
  return distance < 1000 ? `${Math.floor(distance)} m` : `${(distance / 1000).toFixed(1)} km`;
}

export function mediaSummary(photoCount: number, videoCount: number) {
  return [
    photoCount > 0 ? t("写真 {0}枚", photoCount) : "",
    videoCount > 0 ? t("動画 {0}本", videoCount) : "",
  ].filter(Boolean).join(" · ") || t("メディアなし");
}
