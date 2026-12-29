const FOCUSABLE = "a[href], button, input:not([type=hidden]), select, textarea, summary, video[controls], [tabindex]";

function canFocus(element: HTMLElement): boolean {
  return element.isConnected && element.tabIndex >= 0 && !element.matches(":disabled") && !element.closest("[inert]") && element.checkVisibility();
}

/** What Tab reaches inside [container], in order. */
export function focusableIn(container: ParentNode): HTMLElement[] {
  return [...container.querySelectorAll<HTMLElement>(FOCUSABLE)].filter(canFocus);
}

export function topModal(): HTMLElement | undefined {
  return [...document.querySelectorAll<HTMLElement>("[data-modal]")].at(-1);
}

/** An element that had the focus, and what stood around it at that time. */
export type FocusMark = { element: HTMLElement; before: HTMLElement[]; after: HTMLElement[] };

export function markFocus(element: HTMLElement): FocusMark {
  const all = focusableIn(element.closest("[data-modal]") ?? document);
  const isAfter = (other: HTMLElement) => Boolean(element.compareDocumentPosition(other) & Node.DOCUMENT_POSITION_FOLLOWING);
  return { element, before: all.filter((other) => other !== element && !isAfter(other)).reverse(), after: all.filter(isAfter) };
}

/** Focuses the marked element, or its nearest neighbour when it is gone or disabled; only inside [modal] while one is open. */
export function restoreFocus({ element, before, after }: FocusMark, modal?: HTMLElement): void {
  // The items of a list move up when one is removed; a disabled button stays where it was.
  const nearby = element.isConnected ? [...before, ...after] : [...after, ...before];
  const target = [element, ...nearby].find((candidate) => canFocus(candidate) && (!modal || modal.contains(candidate)));
  (target ?? modal)?.focus();
}

/**
 * Keeps the keyboard's place when the focused element is removed or disabled,
 * which would otherwise send the focus back to the start of the page.
 */
export function keepFocus(): void {
  let mark: FocusMark | undefined;
  /** Where the focus went while the marked element was disabled. */
  let moved: Element | undefined;
  document.addEventListener("focusin", (event) => {
    if (event.target instanceof HTMLElement && event.target !== moved) { mark = markFocus(event.target); moved = undefined; }
  });
  // A click on something without a focus leaves it on purpose.
  document.addEventListener("pointerdown", () => { mark = undefined; moved = undefined; }, true);
  document.addEventListener("keydown", () => { if (moved instanceof HTMLElement) { mark = markFocus(moved); moved = undefined; } }, true);
  new MutationObserver(() => {
    if (!mark) return;
    const active = document.activeElement;
    if (moved && active === moved) {
      // Back to a button that was only disabled while it worked, or to what took its place.
      if (mark.element.isConnected && !canFocus(mark.element)) return;
      moved = undefined;
      restoreFocus(mark, topModal());
      return;
    }
    if (active && active !== document.body && !active.matches(":disabled")) return;
    if (canFocus(mark.element)) return;
    const lost = mark;
    // Set before focusing, so the focusin above keeps the mark.
    const watch = (event: FocusEvent) => { moved = event.target instanceof Element ? event.target : undefined; };
    document.addEventListener("focusin", watch, { capture: true, once: true });
    restoreFocus(lost, topModal());
    document.removeEventListener("focusin", watch, true);
  }).observe(document.body, { subtree: true, childList: true, attributes: true, attributeFilter: ["disabled", "inert"] });
}
