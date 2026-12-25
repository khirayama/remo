import { describe, expect, it } from "vitest";
import { blockSync, holdSync } from "./sync-lock";

const settled = async (promise: Promise<unknown>) => {
  let done = false;
  void promise.then(() => { done = true; }, () => { done = true; });
  await new Promise((resolve) => setTimeout(resolve, 20));
  return done;
};

describe("sync lock between tabs", () => {
  it("waits for every running backup and holds back new ones", async () => {
    const signal = new AbortController().signal;
    const first = await holdSync("shared", signal);
    const second = await holdSync("shared", signal);
    const blocked = blockSync("shared");
    first();
    expect(await settled(blocked)).toBe(false);
    second();
    const release = await blocked;

    const next = holdSync("shared", signal);
    expect(await settled(next)).toBe(false);
    release();
    (await next)();
  });

  it("stops waiting when the backup is cancelled", async () => {
    const release = await blockSync("cancelled");
    const controller = new AbortController();
    const waiting = holdSync("cancelled", controller.signal);
    controller.abort();
    await expect(waiting).rejects.toThrow();
    release();
  });

  it("keeps the records of different accounts apart", async () => {
    const release = await blockSync("one");
    (await holdSync("two", new AbortController().signal))();
    release();
  });
});
