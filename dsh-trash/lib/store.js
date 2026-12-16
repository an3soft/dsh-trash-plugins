// Core of dsh-trash: the durable deletion bin shared with the existing
// trash-session skill and the host cleanup script (Clear-DshSessions.ps1).
//
// The file is <DSH_HOME>/trash.json: a JSON array whose entries are either a
// bare session id (legacy spelling) or { sessionId, addedAt }. Nothing in this
// module ever deletes a session; physical deletion stays on the host.

import fs from "node:fs";
import os from "node:os";
import path from "node:path";

/** A failure the user can fix (bad file, bad id), safe to render as command text. */
export class TrashStoreError extends Error {
  constructor(message) {
    super(message);
    this.name = "TrashStoreError";
  }
}

/**
 * Session ids are used as JSON values and later as directory names by the host
 * cleanup script. Keep the accepted alphabet narrow so a crafted id cannot
 * become a path traversal or an absolute path.
 */
const SESSION_ID = /^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$/;

/** Validate one id and return it unchanged. */
export function assertSessionId(id) {
  if (typeof id !== "string" || !SESSION_ID.test(id)) {
    throw new TrashStoreError(
      `Not a valid session id: ${JSON.stringify(id)}. ` +
        "Expected letters, digits, '.', '_' or '-' (max 128 chars).",
    );
  }
  return id;
}

/** Resolve the Harness home exactly like dsh-home-paths: explicit, $DSH_HOME, ~/.dsh. */
export function resolveDshHome(configured) {
  if (typeof configured === "string" && configured.trim().length > 0) {
    return path.resolve(configured.trim());
  }
  const fromEnv = process.env.DSH_HOME;
  if (typeof fromEnv === "string" && fromEnv.trim().length > 0) {
    return path.resolve(fromEnv.trim());
  }
  return path.join(os.homedir(), ".dsh");
}

/** Absolute path of the bin file for a home override. */
export function trashFilePath(options = {}) {
  return path.join(resolveDshHome(options.dshHome), "trash.json");
}

/** The id an entry carries, for both supported spellings. */
export function entryId(entry) {
  if (typeof entry === "string") return entry;
  if (entry && typeof entry === "object" && typeof entry.sessionId === "string") {
    return entry.sessionId;
  }
  return undefined;
}

function normalizeEntry(entry) {
  const id = entryId(entry);
  if (id === undefined) return undefined;
  assertSessionId(id);
  if (typeof entry === "string") return { sessionId: id };
  return { ...entry, sessionId: id };
}

function readRaw(file) {
  try {
    return fs.readFileSync(file, "utf8");
  } catch (error) {
    if (error && error.code === "ENOENT") return "";
    throw error;
  }
}

/**
 * Read the bin. A corrupt file is reported instead of being silently treated
 * as empty: overwriting it would lose every id the user already marked.
 */
export function readTrash(options = {}) {
  const file = trashFilePath(options);
  const raw = readRaw(file).replace(/^\uFEFF/, "");
  if (raw.trim().length === 0) return { file, entries: [] };

  let parsed;
  try {
    parsed = JSON.parse(raw);
  } catch {
    throw new TrashStoreError(
      `${file} is not valid JSON; fix or move it away before changing the bin.`,
    );
  }
  if (!Array.isArray(parsed)) {
    throw new TrashStoreError(`${file} must contain a JSON array; refusing to overwrite it.`);
  }

  const entries = [];
  const seen = new Set();
  for (const item of parsed) {
    const entry = normalizeEntry(item);
    if (entry === undefined) continue;
    if (seen.has(entry.sessionId)) continue;
    seen.add(entry.sessionId);
    entries.push(entry);
  }
  return { file, entries };
}

function writeTrash(file, entries) {
  fs.mkdirSync(path.dirname(file), { recursive: true });
  const body = `${JSON.stringify(entries, null, 2)}\n`;
  const tmp = `${file}.tmp-${process.pid}-${Date.now()}`;
  let mode;
  try {
    mode = fs.statSync(file).mode & 0o777;
  } catch {
    mode = undefined;
  }
  try {
    fs.writeFileSync(tmp, body, { encoding: "utf8", mode: 0o666 });
    if (mode !== undefined) fs.chmodSync(tmp, mode);
    fs.renameSync(tmp, file);
  } catch (error) {
    try {
      fs.unlinkSync(tmp);
    } catch {
      // best effort: the original file is untouched either way
    }
    throw error;
  }
}

/**
 * Add ids to the bin, keeping the existing order and `addedAt` values.
 * @returns {{added: string[], already: string[], entries: object[], file: string}}
 */
export function addToTrash(ids, options = {}) {
  const wanted = [...new Set(ids.map(assertSessionId))];
  const { file, entries } = readTrash(options);
  const present = new Set(entries.map(entryId));
  const added = [];
  const already = [];
  const now = new Date().toISOString();
  for (const id of wanted) {
    if (present.has(id)) {
      already.push(id);
      continue;
    }
    present.add(id);
    entries.push({ sessionId: id, addedAt: now });
    added.push(id);
  }
  if (added.length > 0) writeTrash(file, entries);
  return { added, already, entries, file };
}

/**
 * Remove ids from the bin. Unknown ids are reported rather than treated as
 * success, so a typo in a restore command is visible.
 * @returns {{removed: string[], missing: string[], entries: object[], file: string}}
 */
export function removeFromTrash(ids, options = {}) {
  const wanted = [...new Set(ids.map(assertSessionId))];
  const { file, entries } = readTrash(options);
  const gone = new Set(wanted);
  const removed = [];
  for (const id of wanted) {
    if (entries.some((entry) => entryId(entry) === id)) removed.push(id);
  }
  const kept = entries.filter((entry) => !gone.has(entryId(entry)));
  if (removed.length > 0) writeTrash(file, kept);
  const missing = wanted.filter((id) => !removed.includes(id));
  return { removed, missing, entries: kept, file };
}

/** Read-only view used by `/trash list` and the CLI. */
export function listTrash(options = {}) {
  return readTrash(options);
}