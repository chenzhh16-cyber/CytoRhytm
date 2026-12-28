globalThis.CYTO_REPO = "https://github.com/chenzhh16-cyber/CytoRhytm";
function preference(key, value) {
  try {
    if (value === undefined) return localStorage.getItem("cytorhytm-" + key);
    localStorage.setItem("cytorhytm-" + key, value);
  } catch { /* The preview works with storage disabled. */ }
}
if (typeof document !== "undefined") {
  const systemTheme = matchMedia("(prefers-color-scheme: dark)");
  document.documentElement.dataset.theme = preference("theme") || (systemTheme.matches ? "dark" : "light");
}
