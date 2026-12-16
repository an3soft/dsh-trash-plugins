// dsh-trash-ui — browser half.
//
// DSH 0.2.1-rc.5 has no public way to attach an icon to an existing Host
// command row: `CommandDecoration` carries only behavior, and a
// `CommandContribution` may not reuse a Host command name (the client throws on
// that collision). Built-in icons come from a private map keyed by first-party
// definition ids.
//
// Until that API grows an icon field, this module decorates the rendered slash
// menu: it finds the `trash` / `restore` option rows and inserts the same kind
// of 14px SVG glyph the built-in rows carry. It never changes command
// behavior, argument handling, or logging; removing this package only removes
// the glyphs.
//
// The bundle is a hand-written DSH client artifact (the `__ModuleLoader__`
// factory form produced by tsdown), so it needs no build step.

window.__ModuleLoader__.load({
  id: "dsh-trash-ui",
  factory: (require) => {
    var module = { exports: {} };
    var exports = module.exports;
    Object.defineProperty(exports, Symbol.toStringTag, { value: "Module" });

    let react;
    let primitives;
    try {
      react = require("react");
    } catch {
      react = undefined;
    }
    try {
      primitives = require("@deepseek-ai/dsh-client-ui-primitives");
    } catch {
      primitives = undefined;
    }

    const SVG_ATTRS =
      'width="14" height="14" viewBox="0 0 24 24" fill="none" stroke="currentColor" ' +
      'stroke-width="1.6" stroke-linecap="round" stroke-linejoin="round"';
    const ICONS = {
      trash:
        `<svg ${SVG_ATTRS} aria-hidden="true">` +
        '<path d="M4 7h16"/><path d="M9 7V4h6v3"/>' +
        '<path d="M6 7l1 13h10l1-13"/><path d="M10 11v6M14 11v6"/>' +
        "</svg>",
      restore:
        `<svg ${SVG_ATTRS} aria-hidden="true">` +
        '<path d="M4 12a8 8 0 1 0 3-6.2"/><path d="M4 4v5h5"/>' +
        "</svg>",
    };
    const MARK = "data-dsh-trash-icon";
    const LABEL_MARK = "data-dsh-trash-label";
    // Match the built-in row glyph: the row itself already carries `gap:6px`,
    // so an extra margin here is what made the icon look detached.
    const ICON_STYLE =
      "display:inline-flex;flex:none;align-items:center;justify-content:center;" +
      "width:14px;height:14px;color:var(--dsw-alias-menu-icon);pointer-events:none";

    /** The visible command-name node of one menu row, if it is ours. */
    function findNameNode(row) {
      for (const node of row.querySelectorAll("span")) {
        if (node.children.length !== 0) continue;
        const text = (node.textContent ?? "").trim().toLowerCase();
        if (text === "trash" || text === "restore") return { node, name: text };
      }
      return undefined;
    }

    /** Insert the glyph once per rendered row. */
    function decorate(root) {
      if (root === undefined || root === null || typeof root.querySelectorAll !== "function") return;
      for (const row of root.querySelectorAll('button[role="option"]')) {
        if (row.querySelector(`[${MARK}]`) !== null) continue;
        // A built-in row already owns an icon; never draw a second one.
        if (row.querySelector("svg") !== null) continue;
        const found = findNameNode(row);
        if (found === undefined) continue;
        const glyph = document.createElement("span");
        glyph.setAttribute(MARK, found.name);
        glyph.setAttribute("aria-hidden", "true");
        glyph.style.cssText = ICON_STYLE;
        glyph.innerHTML = ICONS[found.name];
        row.insertBefore(glyph, found.node);
        // Visual title without touching the command name: React still owns
        // the text, search and argument parsing still see `trash`/`restore`.
        found.node.style.textTransform = "capitalize";
        found.node.setAttribute(LABEL_MARK, found.name);
      }
    }

    function removeGlyphs(root) {
      if (root === undefined || root === null || typeof root.querySelectorAll !== "function") return;
      for (const glyph of root.querySelectorAll(`[${MARK}]`)) glyph.remove();
      for (const label of root.querySelectorAll(`[${LABEL_MARK}]`)) {
        label.style.textTransform = "";
        label.removeAttribute(LABEL_MARK);
      }
    }


    // Command results in Chat use a disclosure that starts collapsed. For
    // trash/restore the text is the point of the command, so replace the
    // keyed generic card with one whose disclosure starts open. The standard
    // DisclosureRow keeps the row's icon, title, chevron, and click behavior.
    const PRE_STYLE = {
      margin: 0,
      padding: "8px 10px",
      whiteSpace: "pre-wrap",
      overflowWrap: "anywhere",
      fontFamily: "var(--ds-font-family-code)",
      fontSize: "12px",
      lineHeight: "18px",
      color: "var(--dsw-alias-label-secondary)",
      background: "var(--dsw-alias-bg-layer-1)",
      border: "0.5px solid var(--dsw-alias-border-l3)",
      borderRadius: "var(--dsw-radius-md)",
    };

    function commandCard(name, icon) {
      return function TrashCommandCard({ node }) {
        const [open, setOpen] = react.useState(true);
        const text = node?.outcome?.text ?? "";
        const state =
          node?.outcome == null ? "running" : node.outcome.kind === "error" ? "error" : "ok";
        const firstLine = text.split("\n", 1)[0];
        const summary =
          firstLine || (state === "running" ? "Running..." : state === "error" ? "Failed" : "Done");
        return react.createElement(primitives.DisclosureRow, {
          icon: react.createElement(icon, { size: 14 }),
          title: name === "trash" ? "Trash" : "Restore",
          running: state === "running",
          open: text.length > 0 && open,
          expandable: text.length > 0,
          expandOnRowClick: true,
          keepContentWhenOpen: true,
          onToggle: () => setOpen((value) => !value),
          collapsedContent: react.createElement(
            react.Fragment,
            null,
            // Same 2px dot and 8px side margins the generic command card uses,
            // so the title never runs straight into the summary line.
            react.createElement("span", {
              "aria-hidden": true,
              style: {
                background: "var(--dsw-alias-label-caption)",
                borderRadius: "1px",
                flex: "none",
                width: "2px",
                height: "2px",
                margin: "0 8px",
              },
            }),
            react.createElement(
              "span",
              {
                style: {
                  color: "var(--dsw-alias-label-tertiary)",
                  overflow: "hidden",
                  textOverflow: "ellipsis",
                  whiteSpace: "nowrap",
                  minWidth: 0,
                },
              },
              summary,
            ),
          ),
          children:
            text.length > 0
              ? react.createElement("pre", { style: PRE_STYLE }, text)
              : undefined,
        });
      };
    }

    function registerCommandCards(ctx) {
      if (react === undefined || primitives === undefined) return;
      if (primitives.DisclosureRow === undefined || primitives.DisclosureRow === null) return;
      const wire = (slots) => {
        if (slots === undefined || typeof slots.inject !== "function") return;
        if (typeof slots.register !== "function") return;
        const cards = {
          trash: primitives.IconTrashOutlineRegular,
          restore: primitives.IconUnarchiveOutlineRegular,
        };
        for (const [name, icon] of Object.entries(cards)) {
          if (icon === undefined || icon === null) continue;
          slots.inject("conversation.chat.commandview", () => {
            return slots.register(
              { name: "conversation.chat.commandview", key: name },
              commandCard(name, icon),
            );
          });
        }
      };
      try {
        if (ctx.slots !== undefined) {
          wire(ctx.slots);
        } else if (typeof ctx.inject === "function") {
          // The client module may materialize before the slot-owning plugin.
          ctx.inject(["slots"], (scope) => wire(scope.slots));
        }
      } catch (error) {
        // The menu icons are independent of this optional enhancement. A slot
        // mismatch must not fail the whole client module.
        console.warn("dsh-trash-ui: command result card unavailable:", error);
      }
    }

    function apply(ctx) {
      registerCommandCards(ctx);
      if (typeof document === "undefined") return;
      let frame = 0;
      const schedule = () => {
        if (frame !== 0) return;
        frame = requestAnimationFrame(() => {
          frame = 0;
          decorate(document);
        });
      };
      const observer = new MutationObserver(schedule);

      ctx.effect(() => {
        const start = () => {
          if (document.body === null) {
            requestAnimationFrame(start);
            return;
          }
          observer.observe(document.body, { childList: true, subtree: true });
          decorate(document);
        };
        start();
        return () => {
          observer.disconnect();
          if (frame !== 0) cancelAnimationFrame(frame);
          removeGlyphs(document);
        };
      }, "dsh-trash-ui: slash-menu icons");
    }

    // Cordis requires an explicit inject declaration before a plugin may read
    // `ctx.slots`; without it the property access throws and the whole client
    // plugin fails activation. The menu decorator does not need the slot
    // service, but the result-card registration does, so it is a hard
    // dependency of this module.
    exports.inject = ["slots"];
    exports.apply = apply;
    return module.exports;
  },
});