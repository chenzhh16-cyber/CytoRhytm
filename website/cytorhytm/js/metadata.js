// Shared by the Worker and the language selector, including file:// previews.
globalThis.CYTORHYTM_METADATA = (lang, explicit = false) => {
  const root = "https://labrhytm.com/cytorhytm/";
  const url = explicit ? root + "?lang=" + lang : root;
  const {title, metaDesc} = globalThis.CYTORHYTM_I18N[lang];
  const image = root + "assets/board.png";
  const source = {
    "@type": "SoftwareSourceCode", name: "CytoRhytm", url: root,
    codeRepository: globalThis.CYTO_REPO, license: "https://opensource.org/license/gpl-3.0",
    runtimePlatform: "macOS 27+ on Apple silicon", programmingLanguage: ["Swift", "Python", "C"],
    version: globalThis.CYTO_RELEASE.version, downloadUrl: globalThis.CYTO_RELEASE.download,
    isAccessibleForFree: true
  };
  const page = {
    "@context": "https://schema.org", "@type": "WebPage",
    url, name: title, description: metaDesc, inLanguage: lang, image,
    isPartOf: {"@id": "https://labrhytm.com/#website"},
    mainEntity: globalThis.CYTO_REPO ? source : undefined
  };
  const region = {"zh-Hans":"zh-cn","zh-Hant":"zh-tw",en:"en-us",es:"es-es"}[lang];
  return {
    url, json: JSON.stringify(page).replaceAll("<", "\\u003c"),
    labUrl: "https://labrhytm.com/?lang=" + lang,
    labImage: "assets/labrhytm-" + (lang.startsWith("zh") ? "zh" : "en") + ".png",
    appleUrl: "https://support.apple.com/" + region + "/102527"
  };
};
