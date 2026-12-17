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

  // The server writes times for this time zone.
  const zone = Intl.DateTimeFormat().resolvedOptions().timeZone;
  if (zone) document.cookie = `tz=${zone}; path=/; max-age=31536000; samesite=lax${location.protocol === "https:" ? "; secure" : ""}`;

  // A chart's tooltip shows the row of the chart's table for the column under the pointer, or the
  // one the arrow keys went to.
  for (const plot of document.querySelectorAll(".plot")) {
    const svg = plot.querySelector(".columns");
    const cursor = svg.querySelector(".cursor");
    const table = plot.closest("figure").querySelector("table");
    const rows = table.tBodies[0].rows;
    const heads = table.tHead.rows[0].cells;
    const tip = document.createElement("div");
    tip.className = "tip";
    tip.setAttribute("role", "status");
    tip.hidden = true;
    plot.append(tip);
    let at = -1;
    const hide = () => { at = -1; tip.hidden = true; cursor.setAttribute("width", 0); };
    const show = (i) => {
      if (i === at) return;
      at = i;
      const cells = rows[i].cells;
      tip.replaceChildren(cells[0].textContent);
      for (let s = 1; s < cells.length; s++) {
        const line = document.createElement("div");
        const value = document.createElement("strong");
        value.textContent = cells[s].textContent;
        line.append(heads[s].querySelector(".key").cloneNode(), value, heads[s].textContent);
        tip.append(line);
      }
      tip.hidden = false;
      const band = svg.clientWidth / rows.length;
      cursor.setAttribute("x", i * band);
      cursor.setAttribute("width", band);
      // Beside the column, on the side with room.
      const left = svg.getBoundingClientRect().left - plot.getBoundingClientRect().left + i * band;
      const right = left + band + 8;
      tip.style.left = `${Math.max(0, right + tip.offsetWidth <= plot.clientWidth ? right : left - tip.offsetWidth - 8)}px`;
    };
    const move = (e) => {
      const box = svg.getBoundingClientRect();
      const i = Math.floor(((e.clientX - box.left) / box.width) * rows.length);
      if (i >= 0 && i < rows.length) show(i);
    };
    svg.addEventListener("pointermove", move);
    svg.addEventListener("pointerdown", move);
    svg.addEventListener("pointerleave", hide);
    svg.addEventListener("focus", () => { if (at < 0 && svg.matches(":focus-visible")) show(rows.length - 1); });
    svg.addEventListener("blur", hide);
    svg.addEventListener("keydown", (e) => {
      const to = { ArrowLeft: at - 1, ArrowRight: at + 1, Home: 0, End: rows.length - 1 }[e.key];
      if (e.key === "Escape") hide();
      if (to === undefined) return;
      e.preventDefault();
      show(Math.min(Math.max(to, 0), rows.length - 1));
    });
  }
})();
