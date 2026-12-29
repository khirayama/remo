import { expect, test } from "vitest";
import english from "../../../shared/locales/en.json";
import { setLanguage, t } from "./i18n";

const SOURCES = import.meta.glob<string>([
  "./**/*.{ts,tsx}",
  "!./**/*.test.ts",
  "../../ios/Remo/Sources/**/*.swift",
  "../../android/app/src/main/java/**/*.kt",
], { query: "?raw", import: "default", eager: true });
/** Kana, kanji, or just the comma that joins the parts of a spoken sentence. */
const JAPANESE = /[ぁ-んァ-ヶ一-龠]|^、$/;
/** A language is listed under its own name; the others take addresses apart and are never shown. */
const NOT_TRANSLATED = (text: string) => ["日本語", "日本"].includes(text) || text.startsWith("^[0-9");

/** Every Japanese string literal of the three apps, with a file it is in. */
function japaneseTexts(): Map<string, string> {
  const texts = new Map<string, string>();
  for (const [path, source] of Object.entries(SOURCES)) {
    const code = source.replace(/^\s*(\/\/|\/?\*).*$/gm, "");
    for (const [, text] of code.matchAll(/"((?:[^"\\\n]|\\.)*)"/g)) {
      if (JAPANESE.test(text)) texts.set(text.replaceAll("\\n", "\n"), path);
    }
  }
  return texts;
}

const placeholders = (text: string) => (text.match(/\{\d\}/g) ?? []).sort();

test("every Japanese text of the apps has an English one, and no translation is left over", () => {
  const texts = japaneseTexts();
  expect(new Set([...texts.values()].map((path) => path.split(".").pop()))).toEqual(new Set(["ts", "tsx", "swift", "kt"]));
  expect([...texts].filter(([text]) => !(text in english) && !NOT_TRANSLATED(text))).toEqual([]);
  expect(Object.keys(english).filter((text) => !texts.has(text))).toEqual([]);
  for (const [japanese, translated] of Object.entries(english)) {
    expect(placeholders(translated), japanese).toEqual(placeholders(japanese));
    expect(translated).not.toMatch(JAPANESE);
  }
});

test("translates and fills in the arguments", () => {
  setLanguage("ja");
  expect(t("{0}時間{1}分", 2, 5)).toBe("2時間5分");
  setLanguage("en");
  expect(t("{0}時間{1}分", 2, 5)).toBe("2 h 5 min");
  setLanguage("ja");
});
