// Theme only: the stored choice wins over the system preference.
(function () {
  var root = document.documentElement;
  var stored = null;
  try { stored = localStorage.getItem("tema"); } catch (e) {}
  if (stored) root.dataset.theme = stored;
  addEventListener("click", function (event) {
    if (!event.target.closest("#tema")) return;
    var dark = root.dataset.theme
      ? root.dataset.theme === "dark"
      : matchMedia("(prefers-color-scheme: dark)").matches;
    root.dataset.theme = dark ? "light" : "dark";
    try { localStorage.setItem("tema", root.dataset.theme); } catch (e) {}
  });
})();
