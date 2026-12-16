import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
import test from "node:test";
import vm from "node:vm";
import { fileURLToPath } from "node:url";

const bundlePath = path.join(path.dirname(fileURLToPath(import.meta.url)), "..", "lib", "client.js");

function fakeDocument(rows) {
  const glyphs = [];
  const document = {
    body: {},
    querySelectorAll(selector) {
      if (selector === 'button[role="option"]') return rows;
      if (selector === "[data-dsh-trash-icon]") return glyphs.filter((glyph) => glyph.attached);
      if (selector === "[data-dsh-trash-label]") {
        return rows.map((row) => row.nameNode).filter((node) => node.attributes["data-dsh-trash-label"] !== undefined);
      }
      return [];
    },
    createElement() {
      const glyph = {
        attached: false,
        attributes: {},
        style: {},
        innerHTML: "",
        setAttribute(name, value) {
          this.attributes[name] = value;
        },
        remove() {
          this.attached = false;
        },
      };
      glyphs.push(glyph);
      return glyph;
    },
  };
  return { document, glyphs };
}

function fakeRow(name, { hasIcon = false } = {}) {
  const nameNode = {
    children: [],
    textContent: name,
    parent: undefined,
    style: {},
    attributes: {},
    setAttribute(key, value) {
      this.attributes[key] = value;
    },
    removeAttribute(key) {
      delete this.attributes[key];
    },
  };
  const row = {
    inserted: undefined,
    nameNode,
    querySelector(selector) {
      if (selector === "[data-dsh-trash-icon]") return this.inserted ?? null;
      if (selector === "svg") return hasIcon ? {} : null;
      return null;
    },
    querySelectorAll(selector) {
      return selector === "span" ? [nameNode] : [];
    },
    insertBefore(node) {
      this.inserted = node;
      node.attached = true;
      node.parent = this;
    },
  };
  nameNode.parent = row;
  return row;
}

function loadBundle(environment) {
  const code = fs.readFileSync(bundlePath, "utf8");
  let factory;
  const window = {
    __ModuleLoader__: {
      load(definition) {
        factory = definition.factory;
      },
    },
  };
  const context = vm.createContext({
    window,
    document: environment.document,
    MutationObserver: environment.MutationObserver,
    requestAnimationFrame: environment.requestAnimationFrame,
    cancelAnimationFrame: environment.cancelAnimationFrame,
    Symbol,
    console,
  });
  vm.runInContext(code, context, { filename: bundlePath });
  assert.equal(typeof factory, "function", "bundle must register a factory");
  const fakeReact = {
    useState(value) {
      return [value, () => {}];
    },
    createElement(type, props, ...children) {
      return { type, props, children };
    },
  };
  const fakePrimitives = {
    DisclosureRow: function DisclosureRow() {},
    IconTrashOutlineRegular: function IconTrash() {},
    IconUnarchiveOutlineRegular: function IconUnarchive() {},
  };
  return factory((id) => {
    if (id === "react") return fakeReact;
    if (id === "@deepseek-ai/dsh-client-ui-primitives") return fakePrimitives;
    throw new Error(`unexpected require: ${id}`);
  });
}

function fakeSlots() {
  const registered = [];
  return {
    registered,
    slots: {
      inject(name, callback) {
        assert.equal(name, "conversation.chat.commandview");
        callback();
      },
      register(definition, component) {
        registered.push({ definition, component });
        return () => {};
      },
    },
  };
}

test("decorates trash and restore rows with an inline SVG", () => {
  const trash = fakeRow("trash");
  const restore = fakeRow("restore");
  const { document } = fakeDocument([trash, restore]);
  const cleanups = [];
  const { slots, registered } = fakeSlots();
  const ctx = {
    slots,
    effect(callback) {
      cleanups.push(callback());
    },
  };
  const exports = loadBundle({
    document,
    MutationObserver: class {
      observe() {}
      disconnect() {}
    },
    requestAnimationFrame: (callback) => callback(),
    cancelAnimationFrame() {},
  });

  assert.deepEqual([...exports.inject], ["slots"]);
  exports.apply(ctx);

  assert.ok(trash.inserted, "trash row receives a glyph");
  assert.ok(restore.inserted, "restore row receives a glyph");
  assert.match(trash.inserted.innerHTML, /<svg/);
  assert.equal(trash.inserted.attributes["data-dsh-trash-icon"], "trash");
  assert.equal(restore.inserted.attributes["data-dsh-trash-icon"], "restore");
  assert.equal(trash.nameNode.style.textTransform, "capitalize");
  assert.equal(restore.nameNode.style.textTransform, "capitalize");
  assert.doesNotMatch(trash.inserted.style.cssText, /margin-right/);
  assert.deepEqual(registered.map((entry) => entry.definition.key), ["trash", "restore"]);
  assert.equal(typeof registered[0].component, "function");
  assert.equal(cleanups.length, 1);
  cleanups[0]();
  assert.equal(trash.nameNode.style.textTransform, "");
  assert.equal(trash.nameNode.attributes["data-dsh-trash-label"], undefined);
});

test("does not decorate a row that already has an icon or a foreign name", () => {
  const builtin = fakeRow("trash", { hasIcon: true });
  const other = fakeRow("compact");
  const { document } = fakeDocument([builtin, other]);
  const exports = loadBundle({
    document,
    MutationObserver: class {
      observe() {}
      disconnect() {}
    },
    requestAnimationFrame: (callback) => callback(),
    cancelAnimationFrame() {},
  });

  exports.apply({ effect: (callback) => callback() });

  assert.equal(builtin.inserted, undefined);
  assert.equal(other.inserted, undefined);
});

test("the command card starts open and renders the full text", () => {
  const { document } = fakeDocument([]);
  const { slots, registered } = fakeSlots();
  const exports = loadBundle({
    document,
    MutationObserver: class {
      observe() {}
      disconnect() {}
    },
    requestAnimationFrame: (callback) => callback(),
    cancelAnimationFrame() {},
  });
  exports.apply({ slots, effect: (callback) => callback() });

  const trash = registered.find((entry) => entry.definition.key === "trash");
  assert.ok(trash);
  const card = trash.component({ node: { name: "trash", outcome: { kind: "success", text: "line one\nline two" } } });
  assert.equal(card.props.open, true);
  assert.equal(card.props.expandable, true);
  assert.equal(card.props.title, "Trash");
  assert.equal(card.props.children.type, "pre");
  assert.equal(card.props.children.children[0], "line one\nline two");
});

test("cleanup disconnects the observer and removes injected glyphs", () => {
  const trash = fakeRow("trash");
  const { document } = fakeDocument([trash]);
  let disconnected = false;
  let cleanup;
  const exports = loadBundle({
    document,
    MutationObserver: class {
      observe() {}
      disconnect() {
        disconnected = true;
      }
    },
    requestAnimationFrame: (callback) => callback(),
    cancelAnimationFrame() {},
  });

  exports.apply({
    effect(callback) {
      cleanup = callback();
    },
  });
  assert.ok(trash.inserted);
  cleanup();
  assert.equal(disconnected, true);
  assert.equal(trash.inserted.attached, false);
});