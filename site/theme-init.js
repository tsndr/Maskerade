(function () {
  var pref = "auto";
  try {
    var saved = localStorage.getItem("maskerade-theme");
    if (saved === "light" || saved === "dark" || saved === "auto") {
      pref = saved;
    }
  } catch (e) {
    // Ignore storage errors in restricted browsing contexts.
  }
  var prefersDark =
    window.matchMedia && window.matchMedia("(prefers-color-scheme: dark)").matches;
  var resolved = pref === "auto" ? (prefersDark ? "dark" : "light") : pref;
  var root = document.documentElement;
  root.dataset.themePref = pref;
  root.dataset.theme = resolved;
})();
