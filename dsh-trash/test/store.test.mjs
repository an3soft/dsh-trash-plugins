import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { test } from "node:test";

import {
  TrashStoreError,
  addToTrash,
  assertSessionId,
  listTrash,
  readTrash,
  removeFromTrash,
  resolveDshHome,
  trashFilePath,
} from "../lib/store.js";

function tempHome() {
  return fs.mkdtempSync(path.join(os.tmpdir(), "dsh-trash-store-"));
}

test("add creates trash.json in the project shape", () => {
  const home = tempHome();
  const result = addToTrash(["session-1111", "2222"], { dshHome: home });
  assert.deepEqual(result.added, ["session-1111", "2222"]);
  assert.deepEqual(result.already, []);
  assert.equal(result.entries.length, 2);

  const raw = JSON.parse(fs.readFileSync(path.join(home, "trash.json"), "utf8"));
  assert.equal(raw.length, 2);
  assert.equal(raw[0].sessionId, "session-1111");
  assert.match(raw[0].addedAt, /^\d{4}-\d{2}-\d{2}T/);
  assert.equal(raw[1].sessionId, "2222");
});

test("adding the same id twice is idempotent and keeps the original addedAt", () => {
  const home = tempHome();
  addToTrash(["session-1111"], { dshHome: home });
  const first = JSON.parse(fs.readFileSync(path.join(home, "trash.json"), "utf8"))[0].addedAt;

  const again = addToTrash(["session-1111"], { dshHome: home });
  assert.deepEqual(again.added, []);
  assert.deepEqual(again.already, ["session-1111"]);
  const second = JSON.parse(fs.readFileSync(path.join(home, "trash.json"), "utf8"))[0].addedAt;
  assert.equal(second, first);
});

test("legacy bare-string entries are read and rewritten as objects", () => {
  const home = tempHome();
  fs.writeFileSync(path.join(home, "trash.json"), '["session-old"]\n');
  assert.deepEqual(listTrash({ dshHome: home }).entries, [{ sessionId: "session-old" }]);

  addToTrash(["session-new"], { dshHome: home });
  const raw = JSON.parse(fs.readFileSync(path.join(home, "trash.json"), "utf8"));
  assert.deepEqual(raw, [
    { sessionId: "session-old" },
    { sessionId: "session-new", addedAt: raw[1].addedAt },
  ]);
});

test("an empty or missing file is an empty bin", () => {
  const home = tempHome();
  assert.deepEqual(listTrash({ dshHome: home }).entries, []);
  fs.writeFileSync(path.join(home, "trash.json"), "  \n");
  assert.deepEqual(listTrash({ dshHome: home }).entries, []);
});

test("a corrupt file is reported and never overwritten", () => {
  const home = tempHome();
  const file = path.join(home, "trash.json");
  fs.writeFileSync(file, "{ not json");
  assert.throws(
    () => addToTrash(["session-1111"], { dshHome: home }),
    (error) => error instanceof TrashStoreError && /not valid JSON/.test(error.message),
  );
  assert.equal(fs.readFileSync(file, "utf8"), "{ not json");
});

test("a non-array file is reported and never overwritten", () => {
  const home = tempHome();
  const file = path.join(home, "trash.json");
  fs.writeFileSync(file, '{"sessionId":"x"}');
  assert.throws(
    () => addToTrash(["session-1111"], { dshHome: home }),
    (error) => error instanceof TrashStoreError && /JSON array/.test(error.message),
  );
  assert.equal(fs.readFileSync(file, "utf8"), '{"sessionId":"x"}');
});

test("ids that could escape the sessions directory are rejected", () => {
  for (const bad of ["", "../x", "a/b", "/etc/passwd", ".hidden", "x y", "a".repeat(129), 42]) {
    assert.throws(() => assertSessionId(bad), TrashStoreError, String(bad));
  }
  assert.equal(assertSessionId("session-c5b8a2ef-cb35-4063-8396-04036eaacd4f"), "session-c5b8a2ef-cb35-4063-8396-04036eaacd4f");
  assert.equal(assertSessionId("198e0de1-f05b-4308-9a41-11e70d9916fa"), "198e0de1-f05b-4308-9a41-11e70d9916fa");
});

test("duplicate ids inside the file are collapsed on read", () => {
  const home = tempHome();
  fs.writeFileSync(
    path.join(home, "trash.json"),
    JSON.stringify(["session-a", { sessionId: "session-a" }, { sessionId: "session-b" }]),
  );
  assert.deepEqual(listTrash({ dshHome: home }).entries.map((entry) => entry.sessionId), [
    "session-a",
    "session-b",
  ]);
});

test("restore removes ids and reports unknown ones", () => {
  const home = tempHome();
  addToTrash(["session-a", "session-b"], { dshHome: home });
  const result = removeFromTrash(["session-a", "session-typo"], { dshHome: home });
  assert.deepEqual(result.removed, ["session-a"]);
  assert.deepEqual(result.missing, ["session-typo"]);
  assert.deepEqual(listTrash({ dshHome: home }).entries.map((entry) => entry.sessionId), ["session-b"]);
});

test("restoring the last id leaves a valid empty array", () => {
  const home = tempHome();
  addToTrash(["session-a"], { dshHome: home });
  removeFromTrash(["session-a"], { dshHome: home });
  assert.equal(fs.readFileSync(path.join(home, "trash.json"), "utf8"), "[]\n");
  assert.deepEqual(readTrash({ dshHome: home }).entries, []);
});

test("an explicit home wins over $DSH_HOME", () => {
  const previous = process.env.DSH_HOME;
  process.env.DSH_HOME = "/tmp/from-env";
  try {
    assert.equal(resolveDshHome(), "/tmp/from-env");
    assert.equal(resolveDshHome("/tmp/explicit"), "/tmp/explicit");
    assert.equal(trashFilePath({ dshHome: "/tmp/explicit" }), "/tmp/explicit/trash.json");
  } finally {
    if (previous === undefined) delete process.env.DSH_HOME;
    else process.env.DSH_HOME = previous;
  }
});