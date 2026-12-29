// Phoenix and LiveView are loaded as globals from the deps (see the root layout).

// Logs table column widths: drag a header grip, double-click it to reset.
const ColumnResize = {
  mounted() {
    const el = this.el;
    const key = "beamdash:logs-cols";
    const template = (px) => [...px.map((w) => `${w}px`), "minmax(0, 1fr)", "auto"].join(" ");
    const apply = (px) => el.style.setProperty("--logs-cols", template(px));
    const store = (px) => {
      try {
        localStorage.setItem(key, JSON.stringify(px));
      } catch (_e) {}
    };
    const saved = () => {
      try {
        const px = JSON.parse(localStorage.getItem(key));
        return Array.isArray(px) && px.length === 4 ? px : null;
      } catch (_e) {
        return null;
      }
    };
    const measure = (cells) => cells.slice(0, 4).map((c) => Math.round(c.getBoundingClientRect().width));

    const restored = saved();
    if (restored) apply(restored);

    el.addEventListener("pointerdown", (e) => {
      const grip = e.target.closest(".logs-col-grip");
      if (!grip || e.button !== 0) return;
      e.preventDefault();
      const index = Number(grip.dataset.col);
      const start = measure([...grip.parentElement.parentElement.children]);
      const startX = e.clientX;
      const widthsAt = (x) => start.map((w, i) => (i === index ? Math.max(40, w + x - startX) : w));
      const move = (ev) => apply(widthsAt(ev.clientX).map(Math.round));
      const up = (ev) => {
        window.removeEventListener("pointermove", move);
        window.removeEventListener("pointerup", up);
        grip.classList.remove("dragging");
        const px = widthsAt(ev.clientX).map(Math.round);
        apply(px);
        store(px);
      };
      grip.classList.add("dragging");
      window.addEventListener("pointermove", move);
      window.addEventListener("pointerup", up);
    });

    el.addEventListener("dblclick", (e) => {
      if (!e.target.closest(".logs-col-grip")) return;
      el.style.removeProperty("--logs-cols");
      try {
        localStorage.removeItem(key);
      } catch (_e) {}
    });
  },
};

const PersistExplorer = {
  mounted() {
    this.key = "beamdash:" + this.el.dataset.persistKey;
    let saved = null;
    try {
      saved = JSON.parse(localStorage.getItem(this.key));
    } catch (_e) {}
    if (saved) this.pushEvent("restore_settings", saved);
    this.handleEvent("save_settings", (settings) => {
      try {
        localStorage.setItem(this.key, JSON.stringify(settings));
      } catch (_e) {}
    });
  },
};

// Keeps a size the user dragged onto an element with CSS resize. The size is
// kept in CSS variables on <html> (data-size-var is the variable prefix, e.g.
// "--pace-keeper-modal" gives --pace-keeper-modal-w and -h), which LiveView
// never rewrites, and in localStorage across reloads. The element's CSS reads
// those variables, so a server update that drops the inline size keeps it.
const PersistSize = {
  mounted() {
    this.prefix = this.el.dataset.sizeVar;
    this.key = "beamdash:" + this.prefix;
    let size = null;
    try {
      size = JSON.parse(localStorage.getItem(this.key));
    } catch (_e) {}
    if (size) this.set(size.width, size.height);
    this.observer = new ResizeObserver(() => this.save());
    this.observer.observe(this.el);
  },
  destroyed() {
    this.observer.disconnect();
  },
  set(width, height) {
    const style = document.documentElement.style;
    if (width) style.setProperty(this.prefix + "-w", width);
    if (height) style.setProperty(this.prefix + "-h", height);
  },
  save() {
    const { width, height } = this.el.style;
    if (!width && !height) return;
    this.set(width, height);
    try {
      localStorage.setItem(this.key, JSON.stringify({ width, height }));
    } catch (_e) {}
  },
};

// Drag handle that resizes something by setting a CSS variable on <html>.
// The size lives outside the LiveView-rendered DOM, so updates from the
// server never reset it, and it is remembered (localStorage) across reloads.
//
//   data-var        CSS variable to set, e.g. "--panel-w"
//   data-axis       "x": width of data-target, measured from its right edge
//                   (the handle sits on its left); "y": height of data-target
//                   from its top (the handle sits below it)
//   data-grow="up"  ("y" only) the handle sits on top and the height is
//                   measured from the bottom edge (a panel docked at the
//                   bottom of the window)
//   data-grow="right" ("x" only) the handle sits on the right and the width
//                   is measured from the left edge (a sidebar)
//   data-target     selector of the element being resized
//   data-min / data-max   bounds in px
//   data-container  ("x" only) selector of the layout; data-keep px of it
//                   are left for the rest
//
// Arrow keys resize in 24 px steps; double-click or Home goes back to
// the default size.
const Resizer = {
  mounted() {
    const el = this.el;
    const d = el.dataset;
    const root = document.documentElement;
    const key = "beamdash:" + d.var;
    const store = (v) => {
      try {
        v == null ? localStorage.removeItem(key) : localStorage.setItem(key, String(v));
      } catch (_e) {}
    };
    const target = () => document.querySelector(d.target);

    const bounds = () => {
      let max = Number(d.max);
      if (d.axis === "x") {
        const layout = document.querySelector(d.container);
        if (layout) max = Math.min(max, layout.clientWidth - Number(d.keep || 0));
      } else {
        max = Math.min(max, Math.round(window.innerHeight * 0.85));
      }
      return [Number(d.min), Math.max(Number(d.min), max)];
    };

    const set = (px, save) => {
      const [min, max] = bounds();
      const v = Math.round(Math.max(min, Math.min(max, px)));
      root.style.setProperty(d.var, v + "px");
      el.setAttribute("aria-valuenow", v);
      el.setAttribute("aria-valuemin", min);
      el.setAttribute("aria-valuemax", max);
      if (save) store(v);
    };

    const size = () => {
      const t = target();
      if (!t) return 0;
      const r = t.getBoundingClientRect();
      return d.axis === "x" ? r.width : r.height;
    };

    const reset = () => {
      root.style.removeProperty(d.var);
      store(null);
      el.setAttribute("aria-valuenow", Math.round(size()));
    };

    let saved = null;
    try {
      saved = localStorage.getItem(key);
    } catch (_e) {}
    if (saved) set(Number(saved), false);
    else el.setAttribute("aria-valuenow", Math.round(size()));

    el.addEventListener("pointerdown", (e) => {
      if (e.button !== 0) return;
      const t = target();
      if (!t) return;
      e.preventDefault();
      const r = t.getBoundingClientRect();
      el.setPointerCapture(e.pointerId);
      el.classList.add("dragging");
      document.body.classList.add("resizing-" + d.axis);

      const move = (ev) =>
        set(
          d.axis === "x"
            ? d.grow === "right"
              ? ev.clientX - r.left
              : r.right - ev.clientX
            : d.grow === "up"
              ? r.bottom - ev.clientY
              : ev.clientY - r.top,
          false,
        );
      const up = (ev) => {
        el.releasePointerCapture(ev.pointerId);
        el.removeEventListener("pointermove", move);
        el.removeEventListener("pointerup", up);
        el.removeEventListener("pointercancel", up);
        el.classList.remove("dragging");
        document.body.classList.remove("resizing-" + d.axis);
        set(size(), true);
      };
      el.addEventListener("pointermove", move);
      el.addEventListener("pointerup", up);
      el.addEventListener("pointercancel", up);
    });

    el.addEventListener("dblclick", reset);

    el.addEventListener("keydown", (e) => {
      // the process panel grows to the left, a sidebar to the right; a log
      // grows downwards, the dock up
      const up = d.grow === "up";
      const right = d.grow === "right";
      const grow = d.axis === "x" ? (right ? "ArrowRight" : "ArrowLeft") : up ? "ArrowUp" : "ArrowDown";
      const shrink = d.axis === "x" ? (right ? "ArrowLeft" : "ArrowRight") : up ? "ArrowDown" : "ArrowUp";
      if (e.key === grow || e.key === shrink) {
        e.preventDefault();
        set(size() + (e.key === grow ? 24 : -24), true);
      } else if (e.key === "Home") {
        e.preventDefault();
        reset();
      }
    });
  },
};

// Keeps --dock-actual on <html> at the dock's real height, so the page can
// leave room for it at the bottom (the dock's height follows its panels).
const DockSpacer = {
  mounted() {
    const root = document.documentElement;
    const set = () => root.style.setProperty("--dock-actual", this.el.offsetHeight + "px");
    this.observer = new ResizeObserver(set);
    this.observer.observe(this.el);
    set();
  },
  destroyed() {
    this.observer.disconnect();
    document.documentElement.style.removeProperty("--dock-actual");
  },
};

// The tab bar: tabs that do not fit move into "More ▾" (never the current
// one), and keyboard shortcuts: g then a tab's key, ? lists them.
const NavOverflow = {
  mounted() {
    this.fit = () => this.layout();
    this.resize = new ResizeObserver(this.fit);
    this.resize.observe(this.el);
    this.layout();

    this.pending = null;
    this.onKey = (e) => this.key(e);
    window.addEventListener("keydown", this.onKey);
    this.onHelp = (e) => {
      if (e.target.closest("[data-shortcuts-open]")) this.help();
    };
    document.addEventListener("click", this.onHelp);
    // the Plugins menu closes on a pick or a click elsewhere
    this.onMenuClick = (e) => {
      const menu = this.el.querySelector(".tabs-plugins[open]");
      if (menu && (!menu.contains(e.target) || e.target.closest("a"))) menu.open = false;
    };
    document.addEventListener("click", this.onMenuClick);
    // the More menu closes on a pick or a click elsewhere
    this.onMoreMenuClick = (e) => {
      const more = this.el.querySelector(".tabs-more[open]");
      if (more && (!more.contains(e.target) || e.target.closest("a"))) more.open = false;
    };
    document.addEventListener("click", this.onMoreMenuClick);
  },
  updated() { this.layout(); },
  destroyed() {
    this.resize.disconnect();
    window.removeEventListener("keydown", this.onKey);
    document.removeEventListener("click", this.onHelp);
    document.removeEventListener("click", this.onMenuClick);
    document.removeEventListener("click", this.onMoreMenuClick);
  },

  layout() {
    const nav = this.el;
    const tabs = [...nav.querySelectorAll(":scope > a.tab")];
    const seps = [...nav.querySelectorAll(":scope > .tab-sep")];
    const more = nav.querySelector(".tabs-more");
    const menu = more.querySelector(".tabs-more-menu");
    const wasOpen = more.open;
    tabs.forEach((t) => t.classList.remove("overflowed"));
    seps.forEach((s) => s.classList.remove("overflowed"));
    more.hidden = true;
    menu.replaceChildren();
    // Keep Modules and Console in More, except for the active tab.
    const hidden = tabs.filter((t) => t.dataset.overflowLast === "true" && !t.classList.contains("active"));
    hidden.forEach((t) => t.classList.add("overflowed"));
    if (hidden.length === 0 && nav.scrollWidth <= nav.clientWidth) return;

    more.hidden = false;
    more.open = wasOpen;
    // Hide additional tabs from the end, keeping the current tab visible.
    for (const t of [...tabs].reverse()) {
      if (nav.scrollWidth <= nav.clientWidth) break;
      if (t.classList.contains("active") || t.classList.contains("overflowed")) continue;
      t.classList.add("overflowed");
      hidden.splice(0, 0, t);
    }
    // a divider with nothing visible after it goes too
    seps.forEach((s) => {
      let n = s.nextElementSibling, shown = false;
      while (n && n.classList.contains("tab")) {
        if (!n.classList.contains("overflowed")) shown = true;
        n = n.nextElementSibling;
      }
      if (!shown) s.classList.add("overflowed");
    });
    for (const t of hidden) {
      const item = t.cloneNode(true);
      item.classList.remove("overflowed");
      item.setAttribute("role", "menuitem");
      item.addEventListener("click", () => { more.open = false; });
      menu.append(item);
    }
  },

  key(e) {
    if (e.ctrlKey || e.metaKey || e.altKey) return;
    const t = e.target;
    if (t.closest("input, textarea, select, [contenteditable]")) return;
    const dialog = document.getElementById("shortcuts");
    if (e.key === "?") { e.preventDefault(); this.help(); return; }
    if (this.pending) {
      clearTimeout(this.pending);
      this.pending = null;
      const link = document.querySelector(`a.tab[data-key="${CSS.escape(e.key)}"]`);
      if (link) {
        e.preventDefault();
        if (dialog && dialog.open) dialog.close();
        link.click();
      }
      return;
    }
    if (e.key === "g") this.pending = setTimeout(() => { this.pending = null; }, 1500);
  },

  help() {
    const dialog = document.getElementById("shortcuts");
    if (!dialog) return;
    dialog.open ? dialog.close() : dialog.showModal();
  },
};

// The namespace field: a text input with a themed list of the namespaces
// found in the cluster (data-options), filtered as you type. The list is
// built here and marked phx-update="ignore", so server refreshes keep it open.
// Picking a namespace lists its pods straight away; a typed name waits for
// Enter or "List pods" (any name is accepted). Focus opens the list only
// while the field is empty: once a namespace is chosen, typing or the arrow
// keys bring it back.
const NamespaceCombobox = {
  mounted() {
    this.input = this.el.querySelector("input");
    this.list = this.el.querySelector("ul");
    this.filtering = false;
    this.render();
    this.close();

    this.input.addEventListener("focus", () => {
      this.filtering = false;
      if (this.input.value === "") this.open();
    });
    this.input.addEventListener("input", () => { this.filtering = true; this.open(); });
    this.input.addEventListener("blur", () => this.close());
    this.input.addEventListener("keydown", (e) => this.key(e));
    this.input.closest("form").addEventListener("submit", () => this.close());
    this.list.addEventListener("mousedown", (e) => {
      const item = e.target.closest("li");
      if (!item) return;
      e.preventDefault();
      this.choose(item);
    });
  },
  updated() { this.render(); },

  render() {
    const options = JSON.parse(this.el.dataset.options || "[]");
    const query = this.filtering ? this.input.value.toLowerCase() : "";
    this.list.replaceChildren(
      ...options
        .filter((name) => name.toLowerCase().includes(query))
        .map((name) => {
          const item = document.createElement("li");
          item.setAttribute("role", "option");
          item.dataset.value = name;
          item.textContent = name;
          return item;
        }),
    );
    this.active = -1;
  },

  open() {
    this.render();
    if (this.list.childElementCount === 0) return this.close();
    this.list.hidden = false;
    this.input.setAttribute("aria-expanded", "true");
  },

  close() {
    this.list.hidden = true;
    this.input.setAttribute("aria-expanded", "false");
  },

  choose(item) {
    this.input.value = item.dataset.value;
    this.close();
    this.input.form.requestSubmit();
  },

  move(step) {
    const items = [...this.list.children];
    if (items.length === 0) return;
    this.active = (this.active + step + items.length) % items.length;
    items.forEach((item, i) => item.setAttribute("aria-selected", String(i === this.active)));
    items[this.active].scrollIntoView({ block: "nearest" });
  },

  key(e) {
    if (e.key === "Escape") return this.close();
    if (e.key === "ArrowDown" || e.key === "ArrowUp") {
      e.preventDefault();
      if (this.list.hidden) this.open();
      if (!this.list.hidden) this.move(e.key === "ArrowDown" ? 1 : -1);
    }
    if (e.key === "Enter" && !this.list.hidden && this.active >= 0) {
      e.preventDefault();
      this.choose(this.list.children[this.active]);
    }
  },
};

// A text box with a dropdown of options (the Bench RPC module and function). The
// options come as JSON [value, label] pairs in data-options; typing filters them.
// Picking an option sets the value and fires "input" so the form's phx-change sees it.
const FormCombobox = {
  mounted() {
    this.input = this.el.querySelector("input");
    this.list = this.el.querySelector("ul");
    this.filtering = false;
    this.picking = false;
    this.render();
    this.close();

    this.input.addEventListener("focus", () => { this.filtering = false; this.open(); });
    // a click on the box after a pick (it keeps focus) reopens the list
    this.input.addEventListener("click", () => {
      if (!this.list.hidden) return;
      this.filtering = false;
      this.open();
    });
    this.input.addEventListener("input", () => {
      if (this.picking) return;
      this.filtering = true;
      this.open();
    });
    this.input.addEventListener("blur", () => this.close());
    this.input.addEventListener("keydown", (e) => this.key(e));
    this.list.addEventListener("mousedown", (e) => {
      const item = e.target.closest("li");
      if (!item) return;
      e.preventDefault();
      this.choose(item);
    });
  },
  // A server patch re-sends data-options, but the list is rebuilt only when they change:
  // a rebuild would drop the highlighted item and the hover while the user is moving through it.
  updated() {
    if (this.el.dataset.options !== this.renderedOptions) this.render();
  },

  render() {
    this.renderedOptions = this.el.dataset.options;
    const options = JSON.parse(this.el.dataset.options || "[]");
    const query = this.filtering ? this.input.value.toLowerCase() : "";
    this.list.replaceChildren(
      ...options
        .filter(([value]) => value.toLowerCase().includes(query))
        .map(([value, label]) => {
          const item = document.createElement("li");
          item.setAttribute("role", "option");
          item.dataset.value = value;
          item.textContent = label;
          return item;
        }),
    );
    this.active = -1;
  },

  open() {
    this.render();
    if (this.list.childElementCount === 0) return this.close();
    this.list.hidden = false;
    this.input.setAttribute("aria-expanded", "true");
  },

  close() {
    this.list.hidden = true;
    this.input.setAttribute("aria-expanded", "false");
  },

  choose(item) {
    this.input.value = item.dataset.value;
    this.close();
    this.picking = true;
    this.input.dispatchEvent(new Event("input", { bubbles: true }));
    this.picking = false;
  },

  move(step) {
    const items = [...this.list.children];
    if (items.length === 0) return;
    this.active = (this.active + step + items.length) % items.length;
    items.forEach((item, i) => item.setAttribute("aria-selected", String(i === this.active)));
    items[this.active].scrollIntoView({ block: "nearest" });
  },

  key(e) {
    if (e.key === "Escape") return this.close();
    if (e.key === "ArrowDown" || e.key === "ArrowUp") {
      e.preventDefault();
      if (this.list.hidden) this.open();
      if (!this.list.hidden) this.move(e.key === "ArrowDown" ? 1 : -1);
    }
    if (e.key === "Enter" && !this.list.hidden && this.active >= 0) {
      e.preventDefault();
      this.choose(this.list.children[this.active]);
    }
  },
};

// The Bench run details: a modal <dialog> that opens when rendered. Escape or the
// browser's close reports back, so the server drops the dialog and its state.
// The run's details, as a modal. BenchLive owns which run is open (the show_run and close_run
// events); this hook only opens the dialog, and tells the server when it closes.
const RunDialog = {
  mounted() {
    this.el.addEventListener("close", () => {
      // a dialog the server removed closes too: that close is not the user's, so it is not sent
      if (!this.gone) this.pushEvent("close_run", {});
    });
    if (!this.el.open) this.el.showModal();
  },
  destroyed() {
    this.gone = true;
    if (this.el.open) this.el.close();
  },
};

// The Logs tab: copies or downloads log lines the page pushes as
// "logs-export" ({name, text, mode}); the text never goes through the DOM.
const LogExport = {
  mounted() {
    this.handleEvent("logs-export", ({ name, text, lines, mode }) => {
      if (mode === "copy") {
        const done = (ok, reason) => this.pushEvent("export_done", { ok, lines, reason });
        // navigator.clipboard is only there in a secure context (HTTPS or localhost)
        if (!navigator.clipboard) return done(false, "no_clipboard");
        navigator.clipboard.writeText(text).then(() => done(true), () => done(false));
        return;
      }
      const url = URL.createObjectURL(new Blob([text + "\n"], { type: "text/plain" }));
      const a = document.createElement("a");
      a.href = url;
      a.download = name;
      document.body.append(a);
      a.click();
      a.remove();
      // revoked once the click's download has started
      setTimeout(() => URL.revokeObjectURL(url), 0);
    });
  },
};

// A module's source (the Trace and Profile tabs' source tabs): highlighted
// once with Highlight.js, whose language is the code element's
// language-* class. The element is phx-update="ignore", so it stays so.
// Very large sources are left plain: highlighting them would stall the page.
// Highlight.js (about 120 KB with the Erlang and Elixir grammars) is fetched the
// first time a source is shown, not on every page. The grammars register on the
// library, so they load after it, one at a time.
let highlightLoading = null;
function loadScript(src) {
  return new Promise((resolve, reject) => {
    const script = document.createElement('script');
    script.src = src;
    script.onload = resolve;
    script.onerror = () => {
      script.remove();
      reject(new Error(`${src} failed to load`));
    };
    document.head.appendChild(script);
  });
}
let highlightReady = false;
function loadHighlight() {
  // Gated on the whole chain, not on window.hljs: a grammar that fails after the
  // library loaded must be retried, not skipped.
  if (highlightReady) return Promise.resolve();
  if (!highlightLoading) {
    highlightLoading = ['highlight.min.js', 'erlang.min.js', 'elixir.min.js']
      .reduce((chain, file) => chain.then(() => loadScript(`/assets/vendor/highlight/${file}`)), Promise.resolve())
      .then(() => {
        highlightReady = true;
      })
      .catch((error) => {
        highlightLoading = null;
        throw error;
      });
  }
  return highlightLoading;
}

const Highlight = {
  mounted() {
    if (this.el.textContent.length > 500000) return;
    loadHighlight()
      .then(() => {
        if (!this.dead) window.hljs.highlightElement(this.el);
      })
      .catch((error) => console.error(error));
  },
  destroyed() {
    this.dead = true;
  },
};

// The notebook's source editor paints with the same library, so it asks for it
// too and repaints once it has arrived.
const SourceEditor = {
  ...globalThis.BeamSourceEditor,
  mounted() {
    globalThis.BeamSourceEditor.mounted.call(this);
    loadHighlight()
      .then(() => {
        if (!this.dead) this.paint();
      })
      .catch((error) => console.error(error));
  },
  destroyed() {
    this.dead = true;
    globalThis.BeamSourceEditor.destroyed.call(this);
  },
};

// Capture each Memory patch, including partial updates, and restore after LiveView's focus handling.
const MemoryScroll = {
  onPatchStart(target) {
    const page = document.getElementById("memory-page");
    this.position = page && (target.contains(page) || page.contains(target))
      ? [window.scrollX, window.scrollY] : null;
  },
  onPatchEnd() {
    const position = this.position;
    this.position = null;
    if (position && (window.scrollX !== position[0] || window.scrollY !== position[1])) {
      window.scrollTo(...position);
    }
  },
};

const csrfToken = document.querySelector("meta[name='csrf-token']").getAttribute("content");
const liveSocket = new LiveView.LiveSocket("/live", Phoenix.Socket, {
  params: { _csrf_token: csrfToken },
  dom: { onPatchStart: target => MemoryScroll.onPatchStart(target), onPatchEnd: () => MemoryScroll.onPatchEnd() },
  hooks: { ColumnResize, LogsScroll: globalThis.BeamLogsScroll, KinoChart: globalThis.BeamKinoChart, Resizer, PersistSize, PersistExplorer, DockSpacer, NavOverflow, NamespaceCombobox, FormCombobox, RunDialog, LogExport, Highlight, SourceEditor, ConsoleCompletion: globalThis.BeamConsoleCompletion, ReplConsole: globalThis.BeamReplConsole, NotebookFiles: globalThis.BeamNotebookFiles, CodeMirrorEditor: globalThis.BeamModuleEditor },
});
liveSocket.connect();
window.liveSocket = liveSocket;
