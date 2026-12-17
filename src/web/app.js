// Says so when the live part of a page can't be refreshed: htmx itself keeps quiet about it.
(() => {
  const lost = (yes) => {
    const note = document.getElementById("lost");
    if (note) note.hidden = !yes;
    document.getElementById("live")?.classList.toggle("old", yes);
  };
  document.addEventListener("htmx:error", () => lost(true));
  document.addEventListener("htmx:response:error", () => lost(true));
  document.addEventListener("htmx:after:swap", () => lost(false));

  // Close the user menu on a click elsewhere or Escape.
  const menu = document.querySelector("details.user");
  document.addEventListener("click", (e) => { if (menu && !menu.contains(e.target)) menu.open = false; });
  document.addEventListener("keydown", (e) => {
    if (e.key === "Escape" && menu?.open) { menu.open = false; menu.querySelector("summary").focus(); }
  });
})();
