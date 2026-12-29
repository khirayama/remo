import { useSyncExternalStore } from "react";
import english from "../../../shared/locales/en.json";

export type Language = "ja" | "en";

const ENGLISH: Record<string, string> = english;
let language: Language = "ja";
const listeners = new Set<() => void>();

export const currentLanguage = (): Language => language;

export function setLanguage(next: Language): void {
  if (typeof document !== "undefined") document.documentElement.lang = next;
  if (next === language) return;
  language = next;
  for (const listener of listeners) listener();
}

function onLanguageChange(listener: () => void): () => void {
  listeners.add(listener);
  return () => void listeners.delete(listener);
}

/** Renders the component again in the new language when it changes. */
export function useLanguage(): Language {
  return useSyncExternalStore(onLanguageChange, currentLanguage);
}

/**
 * The Japanese text is the key; `shared/locales/en.json` holds the English for
 * every platform. `{0}`, `{1}`… stand for the arguments.
 */
export function t(text: string, ...args: (string | number)[]): string {
  const translated = language === "en" ? (ENGLISH[text] ?? text) : text;
  return args.length === 0
    ? translated
    : translated.replace(/\{(\d)\}/g, (_, index: string) => String(args[Number(index)]));
}
