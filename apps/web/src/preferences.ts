import { useSyncExternalStore } from "react";
import { setLanguage, type Language } from "./i18n";
import { loadAccountSettings, saveAccountSettings } from "./life-api";

export type Theme = "system" | "light" | "dark";
/** Undefined until chosen on this device or on another one of the account. */
export interface Preferences { theme?: Theme; language?: Language }

declare global {
  interface Window {
    /** public/theme.js */
    applyRemoTheme?: () => void;
  }
}

type Field = keyof Preferences;
const FIELDS: readonly Field[] = ["theme", "language"];
const VALUES: Record<Field, readonly string[]> = { theme: ["system", "light", "dark"], language: ["ja", "en"] };
const keyOf = (field: Field) => `remo:${field}`;
/** Holds the id of the account a choice still has to be saved to. */
const unsavedKeyOf = (field: Field) => `remo:${field}-unsaved`;

let current: Preferences = {};
/** Moves with every choice and every save, so an older answer from the API is not applied over it. */
let revision = 0;

function read(key: string): string | undefined {
  try {
    return localStorage.getItem(key) ?? undefined;
  } catch {
    return undefined;
  }
}

function write(key: string, value: string | undefined): void {
  try {
    if (value === undefined) localStorage.removeItem(key);
    else localStorage.setItem(key, value);
  } catch {
    // Storage may be blocked; the choice then lasts until the page is closed.
  }
}

const deviceLanguage = (): Language => navigator.language.toLowerCase().startsWith("ja") ? "ja" : "en";

const listeners = new Set<() => void>();

function onChange(listener: () => void): () => void {
  listeners.add(listener);
  return () => void listeners.delete(listener);
}

export const currentPreferences = (): Preferences => current;

export function usePreferences(): Preferences {
  return useSyncExternalStore(onChange, currentPreferences);
}

function apply(next: Preferences): void {
  current = next;
  for (const field of FIELDS) write(keyOf(field), next[field]);
  if (typeof window !== "undefined") window.applyRemoTheme?.();
  setLanguage(next.language ?? deviceLanguage());
  for (const listener of listeners) listener();
}

/** Call before the first render. */
export function startPreferences(): void {
  const stored = (field: Field) => {
    const value = read(keyOf(field));
    return value !== undefined && VALUES[field].includes(value) ? value : undefined;
  };
  current = { theme: stored("theme") as Theme | undefined, language: stored("language") as Language | undefined };
  setLanguage(current.language ?? deviceLanguage());
}

/** Applies a choice at once. Without a connection the account gets it at the next sync. */
export async function choosePreference(choice: Preferences, accountId: string | undefined): Promise<void> {
  revision += 1;
  for (const field of FIELDS) if (choice[field] !== undefined) write(unsavedKeyOf(field), accountId);
  apply({ ...current, ...choice });
  if (accountId) await save(choice);
}

async function save(changes: Preferences): Promise<void> {
  const saved = revision;
  await saveAccountSettings(changes);
  if (revision !== saved) return;
  for (const field of FIELDS) if (changes[field] !== undefined) write(unsavedKeyOf(field), undefined);
  revision += 1;
}

/**
 * Takes over what the account holds. A choice it does not have yet goes the
 * other way: one made here before signing in, or one that could not be saved.
 */
export async function syncPreferences(accountId: string): Promise<void> {
  const started = revision;
  const account = await loadAccountSettings();
  if (revision !== started || !account) return;
  const next: Preferences = { theme: account.theme ?? undefined, language: account.language ?? undefined };
  const changes: Preferences = {};
  const keepsMine = (field: Field) => current[field] !== undefined && (next[field] === undefined || read(unsavedKeyOf(field)) === accountId);
  if (keepsMine("theme")) changes.theme = next.theme = current.theme;
  if (keepsMine("language")) changes.language = next.language = current.language;
  apply(next);
  if (FIELDS.some((field) => changes[field] !== undefined)) await save(changes);
}

/** The appearance public/theme.js applied. */
export function useDarkTheme(): boolean {
  return useSyncExternalStore((listener) => {
    const observer = new MutationObserver(listener);
    observer.observe(document.documentElement, { attributeFilter: ["data-theme"] });
    return () => observer.disconnect();
  }, () => document.documentElement.dataset.theme === "dark");
}
