globalThis.CYTO_REPO = "https://github.com/chenzhh16-cyber/CytoRhytm";
globalThis.CYTO_RELEASE = Object.freeze({
  version: "0.3.2", build: 8, minimumOS: "27.0",
  download: "https://downloads.labrhytm.com/cytorhytm/8/CytoRhytm-0.3.2-8-arm64.zip",
  source: "https://github.com/chenzhh16-cyber/CytoRhytm/tree/v0.3.2"
});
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
