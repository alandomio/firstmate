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

// The periodic refresh would wipe an answer being typed or an open in-place
// form. A closed in-place form holds the current text, not typing.
addEventListener("htmx:beforeRequest", function (event) {
  if (!event.detail.elt || event.detail.elt.id !== "main") return;
  if (document.querySelector("details.inplace[open]")) { event.preventDefault(); return; }
  var typing = Array.prototype.some.call(document.querySelectorAll("textarea"), function (t) {
    if (t.closest("details.inplace")) return false;
    return t.value.trim() !== "" || t === document.activeElement;
  });
  var focused = document.activeElement && document.activeElement.closest && document.activeElement.closest("form.aggiungi");
  if (typing || focused) event.preventDefault();
});

// A board card opens its task page in a dialog over the board: closing it, by
// Esc, the X, a click outside or the back button, leaves the board as it was.
// The address follows the dialog, so the task page can be shared or reloaded.
(function () {
  var pushed = false; // the open dialog added a history entry
  function dialog() { return document.getElementById("modale"); }
  function body() { return dialog().querySelector(".modale-corpo"); }
  function fail(target, text) {
    // An error page carries its message in its first warning.
    if (text && /<html/i.test(text)) {
      var risk = new DOMParser().parseFromString(text, "text/html").querySelector(".risk");
      text = risk ? risk.textContent.replace(/^⚠\s*/, "") : "";
    }
    var p = document.createElement("div");
    p.className = "risk";
    p.textContent = "⚠ " + (text || "richiesta non riuscita").trim();
    target.prepend(p);
  }
  function load(verb, url, source) {
    var ctx = { target: body(), select: ".scheda", swap: "innerHTML" };
    if (source) ctx.source = source;
    return htmx.ajax(verb, url, ctx);
  }
  function show(url, push) {
    var d = dialog();
    if (!d || !window.htmx) { location.href = url; return; }
    body().textContent = "Caricamento…";
    d.querySelector(".modale-pagina").href = url;
    if (!d.open) d.showModal();
    if (push) { history.pushState({ modale: url }, "", url); pushed = true; }
    load("GET", url);
  }
  addEventListener("DOMContentLoaded", function () {
    var d = dialog();
    if (!d) return;
    d.addEventListener("close", function () {
      body().textContent = "";
      if (pushed) { pushed = false; history.back(); }
    });
  });
  addEventListener("click", function (event) {
    var d = dialog();
    if (!d) return;
    if (d.open) {
      if (event.target === d || event.target.closest(".modale-chiudi")) d.close();
      return;
    }
    var card = event.target.closest(".card[data-scheda]");
    if (!card || event.button !== 0 || event.ctrlKey || event.metaKey || event.shiftKey || event.altKey) return;
    var link = event.target.closest("a");
    // Other links on the card, such as a pull request, keep their own target.
    if (link && link.getAttribute("href") !== card.dataset.scheda) return;
    event.preventDefault();
    show(card.dataset.scheda, true);
  });
  addEventListener("popstate", function (event) {
    var d = dialog();
    if (!d) return;
    var url = event.state && event.state.modale;
    if (url) { show(url, false); pushed = true; return; }
    pushed = false;
    if (d.open) d.close();
  });
  // A form marked data-modale posts from the dialog and shows the page it leads to there.
  addEventListener("submit", function (event) {
    var d = dialog();
    var form = event.target;
    if (!d || !d.open || !d.contains(form) || !form.hasAttribute("data-modale")) return;
    event.preventDefault();
    load("POST", form.action, form);
  });
  addEventListener("htmx:responseError", function (event) {
    var d = dialog();
    if (d && d.open && d.contains(event.detail.target)) fail(event.detail.target, event.detail.xhr.responseText);
  });
  addEventListener("htmx:sendError", function (event) {
    var d = dialog();
    if (d && d.open && d.contains(event.detail.target)) fail(event.detail.target, "dashboard non raggiungibile");
  });
})();
