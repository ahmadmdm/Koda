// Polls the request status and reloads the page when it changes.
(function () {
  var el = document.getElementById("status");
  if (!el) return;
  var rid = el.getAttribute("data-rid"), current = el.getAttribute("data-status");
  var final = { ready: 1, rejected: 1, expired: 1 };
  if (final[current]) return;
  function poll() {
    fetch("/api/r/" + rid, { cache: "no-store" }).then(function (r) { return r.json(); }).then(function (j) {
      if (j.status !== current) { location.reload(); return; }
      setTimeout(poll, 4000);
    }).catch(function () { setTimeout(poll, 8000); });
  }
  setTimeout(poll, 4000);
})();
