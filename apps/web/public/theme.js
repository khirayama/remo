// Applies the theme before the first paint, and again when it changes here, in
// another tab or on the device (src/preferences.ts).
(() => {
  const systemDark = window.matchMedia("(prefers-color-scheme: dark)");
  // Light, then dark, as index.html lists them.
  const metas = [...document.querySelectorAll('meta[name="theme-color"]')];
  const colors = metas.map((meta) => meta.content);
  const apply = () => {
    let chosen = null;
    try {
      chosen = localStorage.getItem("remo:theme");
    } catch {
      // Storage may be blocked; the device's theme still works.
    }
    const follows = chosen !== "light" && chosen !== "dark";
    document.documentElement.dataset.theme = follows ? (systemDark.matches ? "dark" : "light") : chosen;
    metas.forEach((meta, index) => {
      meta.content = follows ? colors[index] : colors[chosen === "dark" ? 1 : 0];
    });
  };
  window.applyRemoTheme = apply;
  systemDark.addEventListener("change", apply);
  window.addEventListener("storage", apply);
  apply();
})();
