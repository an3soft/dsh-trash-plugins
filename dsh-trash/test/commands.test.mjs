import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { test } from "node:test";

import { runRestoreCommand, runTrashCommand, splitArgs } from "../lib/commands.js";
import { apply, inject, name, normalizeConfig } from "../lib/index.js";

function tempHome() {
  return fs.mkdtempSync(path.join(os.tmpdir(), "dsh-trash-cmd-"));
}

function invocation(rawInput, sessionId = "session-current") {
  return {
    agent: { session: { id: sessionId } },
    rawInput,
    attachments: [],
    signal: new AbortController().signal,
  };
}

function fakeContext(registry) {
  const registrations = new Map();
  return {
    registrations,
    ctx: {
      commands: {
        register(definition) {
          registrations.set(definition.name, definition);
          return () => registrations.delete(definition.name);
        },
      },
      get(service) {
        return service === "workspaceRegistry" ? registry : undefined;
      },
    },
  };
}

function fakeArchive(failing = new Set()) {
  const archived = new Set();
  const calls = { archive: [], unarchive: [] };
  return {
    archived,
    calls,
    api: {
      async archive(id) {
        calls.archive.push(id);
        if (failing.has(id)) throw new Error(`cannot archive ${id}`);
        archived.add(id);
      },
      async unarchive(id) {
        calls.unarchive.push(id);
        archived.delete(id);
      },
    },
  };
}

const waitBackground = () => new Promise((resolve) => setTimeout(resolve, 30));

test("splitArgs ignores extra whitespace and empty input", () => {
  assert.deepEqual(splitArgs("  a\tb\n c "), ["a", "b", "c"]);
  assert.deepEqual(splitArgs(""), []);
  assert.deepEqual(splitArgs(undefined), []);
});

test("/trash without args writes the bin first and archives in the background", async () => {
  const home = tempHome();
  const archive = fakeArchive();
  const result = await runTrashCommand(invocation("   "), {
    dshHome: home,
    archive: archive.api,
    archiveDelayMs: 1,
  });
  assert.equal(result.kind, "success");
  assert.match(result.text, /Moved 1 session/);
  assert.match(result.text, /Archiving in the background/);
  assert.match(result.text, /session-current/);

  const raw = JSON.parse(fs.readFileSync(path.join(home, "trash.json"), "utf8"));
  assert.equal(raw[0].sessionId, "session-current");
  assert.deepEqual(archive.calls.archive, []);

  await waitBackground();
  assert.deepEqual(archive.calls.archive, ["session-current"]);
  assert.deepEqual([...archive.archived], ["session-current"]);
});

test("/trash <ids> writes and then archives named chats, up to a repeat", async () => {
  const home = tempHome();
  const archive = fakeArchive();
  const first = await runTrashCommand(invocation("session-a session-b"), {
    dshHome: home,
    archive: archive.api,
    archiveDelayMs: 1,
  });
  assert.equal(first.kind, "success");
  assert.match(first.text, /Moved 2 session/);
  await waitBackground();
  assert.deepEqual(archive.calls.archive, ["session-a", "session-b"]);

  const second = await runTrashCommand(invocation("session-a"), {
    dshHome: home,
    archive: archive.api,
    archiveDelayMs: 1,
  });
  assert.match(second.text, /Already in the deletion bin/);
  assert.match(second.text, /= session-a/);
  await waitBackground();
  assert.deepEqual(archive.calls.archive, ["session-a", "session-b", "session-a"]);
});

test("/trash always writes the id even when archiving fails", async () => {
  const home = tempHome();
  const archive = fakeArchive(new Set(["session-bad"]));
  const errors = [];
  const result = await runTrashCommand(invocation("session-good session-bad"), {
    dshHome: home,
    archive: archive.api,
    archiveDelayMs: 1,
    onBackgroundError: (action, id, error) => errors.push({ action, id, error }),
  });
  assert.equal(result.kind, "success");
  assert.match(result.text, /Moved 2 session/);
  assert.deepEqual(
    JSON.parse(fs.readFileSync(path.join(home, "trash.json"), "utf8")).map((entry) => entry.sessionId),
    ["session-good", "session-bad"],
  );

  await waitBackground();
  assert.deepEqual(archive.calls.archive, ["session-good", "session-bad"]);
  assert.equal(errors.length, 1);
  assert.equal(errors[0].action, "archive");
  assert.equal(errors[0].id, "session-bad");
  assert.match(errors[0].error.message, /cannot archive session-bad/);
});

test("/trash falls back to bin-only when archive is unavailable", async () => {
  const home = tempHome();
  const result = await runTrashCommand(invocation("session-a"), { dshHome: home });
  assert.equal(result.kind, "success");
  assert.match(result.text, /Archive service is unavailable/);
  const raw = JSON.parse(fs.readFileSync(path.join(home, "trash.json"), "utf8"));
  assert.equal(raw[0].sessionId, "session-a");
});

test("/trash list renders ids and the host step", async () => {
  const home = tempHome();
  await runTrashCommand(invocation("session-a"), { dshHome: home });
  const result = await runTrashCommand(invocation("list"), { dshHome: home });
  assert.equal(result.kind, "success");
  assert.match(result.text, /Deletion bin: 1 session/);
  assert.match(result.text, /session-a/);
  assert.match(result.text, /Clear-DshSessions\.ps1/);
  assert.doesNotMatch(result.text, /-FromTrash/);
  assert.match(result.text, /restore all/);
});

test("/trash list on an empty bin stays friendly", async () => {
  const home = tempHome();
  const result = await runTrashCommand(invocation("list"), { dshHome: home });
  assert.match(result.text, /empty/);
});

test("/trash rejects a path-like id as an error result, not a throw", async () => {
  const home = tempHome();
  const result = await runTrashCommand(invocation("../escape"), { dshHome: home });
  assert.equal(result.kind, "error");
  assert.match(result.text, /Not a valid session id/);
  assert.equal(fs.existsSync(path.join(home, "trash.json")), false);
});

test("/trash reports a corrupt bin without touching it", async () => {
  const home = tempHome();
  const file = path.join(home, "trash.json");
  fs.writeFileSync(file, "garbage");
  const result = await runTrashCommand(invocation(""), { dshHome: home });
  assert.equal(result.kind, "error");
  assert.match(result.text, /not valid JSON/);
  assert.equal(fs.readFileSync(file, "utf8"), "garbage");
});

test("/restore without args removes the current chat but never unarchives it", async () => {
  const home = tempHome();
  const archive = fakeArchive();
  await runTrashCommand(invocation(""), {
    dshHome: home,
    archive: archive.api,
    archiveDelayMs: 1,
  });
  await waitBackground();

  const restored = await runRestoreCommand(invocation(""), {
    dshHome: home,
    archive: archive.api,
    archiveDelayMs: 1,
  });
  assert.equal(restored.kind, "success");
  assert.match(restored.text, /Removed 1 session/);
  assert.match(restored.text, /was not unarchived/);
  await waitBackground();
  assert.deepEqual(archive.calls.unarchive, []);
  assert.deepEqual([...archive.archived], ["session-current"]);
});

test("/restore <ids> removes first and unarchives explicit ids in the background", async () => {
  const home = tempHome();
  const archive = fakeArchive();
  await runTrashCommand(invocation("session-a"), {
    dshHome: home,
    archive: archive.api,
    archiveDelayMs: 1,
  });
  await waitBackground();

  const restored = await runRestoreCommand(invocation("session-a session-archived"), {
    dshHome: home,
    archive: archive.api,
    archiveDelayMs: 1,
  });
  assert.equal(restored.kind, "success");
  assert.match(restored.text, /Removed 1 session/);
  assert.match(restored.text, /Unarchiving in the background/);
  assert.match(restored.text, /session-archived was not in the bin/);
  assert.deepEqual(archive.calls.unarchive, []);

  await waitBackground();
  assert.deepEqual(archive.calls.unarchive, ["session-a", "session-archived"]);
});

test("/restore all empties the bin and unarchives every removed id", async () => {
  const home = tempHome();
  const archive = fakeArchive();
  await runTrashCommand(invocation("session-a session-b"), {
    dshHome: home,
    archive: archive.api,
    archiveDelayMs: 1,
  });
  await waitBackground();

  const restored = await runRestoreCommand(invocation("all"), {
    dshHome: home,
    archive: archive.api,
    archiveDelayMs: 1,
  });
  assert.equal(restored.kind, "success");
  assert.match(restored.text, /Removed 2 session/);
  assert.match(restored.text, /it now holds 0/);
  assert.deepEqual(JSON.parse(fs.readFileSync(path.join(home, "trash.json"), "utf8")), []);

  await waitBackground();
  assert.deepEqual(archive.calls.unarchive, ["session-a", "session-b"]);
  assert.deepEqual([...archive.archived], []);
});

test("/restore all on an empty bin is a no-op", async () => {
  const home = tempHome();
  const result = await runRestoreCommand(invocation("all"), { dshHome: home });
  assert.equal(result.kind, "success");
  assert.match(result.text, /empty/);
});

test("/restore all rejects trailing arguments", async () => {
  const home = tempHome();
  const result = await runRestoreCommand(invocation("all session-a"), { dshHome: home });
  assert.equal(result.kind, "error");
  assert.match(result.text, /Usage: \/restore/);
});

test("/restore logs unarchive failures without failing the result", async () => {
  const home = tempHome();
  const archive = fakeArchive();
  await runTrashCommand(invocation("session-a"), {
    dshHome: home,
    archive: archive.api,
    archiveDelayMs: 1,
  });
  await waitBackground();
  const errors = [];
  const broken = {
    archive: archive.api.archive,
    unarchive: async () => {
      throw new Error("registry unavailable");
    },
  };

  const restored = await runRestoreCommand(invocation("session-a"), {
    dshHome: home,
    archive: broken,
    archiveDelayMs: 1,
    onBackgroundError: (action, id, error) => errors.push({ action, id, error }),
  });
  assert.equal(restored.kind, "success");
  assert.match(restored.text, /Unarchiving in the background/);
  assert.deepEqual(JSON.parse(fs.readFileSync(path.join(home, "trash.json"), "utf8")), []);

  await waitBackground();
  assert.equal(errors.length, 1);
  assert.equal(errors[0].action, "unarchive");
  assert.match(errors[0].error.message, /registry unavailable/);
});

test("apply registers exactly /trash and /restore with the declared injection", () => {
  const { ctx, registrations } = fakeContext();
  apply(ctx, {});
  assert.equal(name, "dsh-trash");
  assert.deepEqual(inject, ["commands"]);
  assert.deepEqual([...registrations.keys()].sort(), ["restore", "trash"]);
  assert.match(registrations.get("trash").input.hint, /list/);
});

test("registered handlers write the bin, use the registry, and return before archiving", async () => {
  const home = tempHome();
  const archive = fakeArchive();
  const { ctx, registrations } = fakeContext({
    archiveSession: archive.api.archive,
    unarchiveSession: archive.api.unarchive,
  });
  apply(ctx, { dshHome: home, archiveDelayMs: 1 });

  const result = await registrations.get("trash").handler(invocation(""));
  assert.equal(result.kind, "success");
  assert.equal(
    JSON.parse(fs.readFileSync(path.join(home, "trash.json"), "utf8"))[0].sessionId,
    "session-current",
  );
  assert.deepEqual(archive.calls.archive, []);

  await new Promise((resolve) => setTimeout(resolve, 30));
  assert.deepEqual(archive.calls.archive, ["session-current"]);

  const restored = await registrations.get("restore").handler(invocation("session-current"));
  assert.equal(restored.kind, "success");
  await new Promise((resolve) => setTimeout(resolve, 30));
  assert.deepEqual(archive.calls.unarchive, ["session-current"]);
});

test("config validation rejects typos, a blank home, and a bad delay", () => {
  assert.deepEqual(normalizeConfig({}), { dshHome: undefined, archiveDelayMs: 2000 });
  assert.throws(() => normalizeConfig({ dshhome: "/x" }), /unknown config key/);
  assert.throws(() => normalizeConfig({ dshHome: "  " }), /nonempty string/);
  assert.throws(() => normalizeConfig({ archiveDelayMs: -1 }), /archiveDelayMs/);
  assert.throws(() => normalizeConfig({ archiveDelayMs: 1.5 }), /archiveDelayMs/);
  assert.throws(() => normalizeConfig({ archiveDelayMs: 60001 }), /archiveDelayMs/);
  assert.throws(() => normalizeConfig([]), /mapping/);
});