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

// The periodic refresh keeps the sections the reader has opened.
(function () {
  var open = [];
  addEventListener("htmx:beforeSwap", function () {
    open = Array.prototype.map.call(document.querySelectorAll("details[id][open]"), function (d) { return d.id; });
  });
  addEventListener("htmx:afterSwap", function () {
    open.forEach(function (id) {
      var d = document.getElementById(id);
      if (d) d.open = true;
    });
  });
})();

// A refresh would wipe an answer being typed.
addEventListener("htmx:beforeRequest", function (event) {
  var typing = Array.prototype.some.call(document.querySelectorAll("textarea"), function (t) {
    return t.value.trim() !== "" || t === document.activeElement;
  });
  if (typing) event.preventDefault();
});
