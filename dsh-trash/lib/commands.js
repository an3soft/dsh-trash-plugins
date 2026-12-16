// Command grammar and rendering for the `/trash` and `/restore` host commands.
// Kept free of Cordis imports so it is directly unit-testable.

import {
  TrashStoreError,
  addToTrash,
  entryId,
  listTrash,
  removeFromTrash,
  trashFilePath,
} from "./store.js";

const HOST_CLEANUP =
  "Physical deletion still runs later on the host " +
  "(Clear-DshSessions.ps1); it stops the container, " +
  "so a marked current chat ends at that moment.";

const ARCHIVE_UNAVAILABLE =
  "Archive service is unavailable in this composition - sessions stay visible until host cleanup.";

// The command result is a detached notice: return it before touching the
// archive so the user sees the bin update even when archiving hides the
// current chat. Archive work is best effort and never changes the result.
const DEFAULT_ARCHIVE_DELAY_MS = 2000;

const USAGE = "Usage: /restore [all | list | <session-id> ...]";

/** Split command input on any whitespace; command grammar is intentionally tiny. */
export function splitArgs(rawInput) {
  return String(rawInput ?? "")
    .trim()
    .split(/\s+/)
    .filter(Boolean);
}

function currentSessionId(invocation) {
  const id = invocation?.agent?.session?.id;
  if (typeof id !== "string" || id.length === 0) {
    throw new TrashStoreError("This chat has no session id yet; name the id explicitly.");
  }
  return id;
}

function renderList(entries, file) {
  if (entries.length === 0) {
    return { kind: "success", text: `The deletion bin is empty.\nBin file: ${file}` };
  }
  const lines = entries.map((entry) => {
    const addedAt = typeof entry.addedAt === "string" ? `  (added ${entry.addedAt})` : "";
    return `  - ${entryId(entry)}${addedAt}`;
  });
  return {
    kind: "success",
    text: [
      `Deletion bin: ${entries.length} session(s).`,
      ...lines,
      "",
      "Take one out with /restore <session-id>, or restore all with /restore all.",
      HOST_CLEANUP,
    ].join("\n"),
  };
}

function failure(error) {
  if (error instanceof TrashStoreError) return { kind: "error", text: error.message };
  throw error;
}

function errorText(error) {
  return error instanceof Error ? error.message : String(error);
}

/** The optional archive adapter supplied by the Host plugin. */
function archiveAccess(options) {
  const archive = options.archive;
  if (
    archive === undefined ||
    archive === null ||
    typeof archive.archive !== "function" ||
    typeof archive.unarchive !== "function"
  ) {
    return undefined;
  }
  return archive;
}

function reportBackgroundError(options, action, id, error) {
  if (typeof options.onBackgroundError === "function") {
    options.onBackgroundError(action, id, error);
    return;
  }
  console.warn(`dsh-trash: ${action} ${id} failed: ${errorText(error)}`);
}

/**
 * Run one best-effort archive/unarchive call per id after the command result
 * has been handed back to the UI. Failures are logged and never affect the
 * bin or the returned text.
 */
function scheduleEach(ids, action, label, options) {
  if (ids.length === 0) return;
  const configured = options.archiveDelayMs;
  const delay =
    Number.isFinite(configured) && configured >= 0
      ? configured
      : DEFAULT_ARCHIVE_DELAY_MS;
  const timer = setTimeout(() => {
    void (async () => {
      for (const id of ids) {
        try {
          await action(id);
        } catch (error) {
          reportBackgroundError(options, label, id, error);
        }
      }
    })();
  }, delay);
  if (typeof timer.unref === "function") timer.unref();
}

/**
 * `/trash` marks the current chat; `/trash <id>...` marks named chats;
 * `/trash list` only reads. The id is written first; archiving (hiding the
 * session) is best effort and runs after the result is returned.
 */
export async function runTrashCommand(invocation, options = {}) {
  const args = splitArgs(invocation.rawInput);
  try {
    if (args[0]?.toLowerCase() === "list") {
      const { entries, file } = listTrash(options);
      return renderList(entries, file);
    }

    const requested = [
      ...new Set(args.length > 0 ? args : [currentSessionId(invocation)]),
    ];
    const { added, already, file } = addToTrash(requested, options);
    const { entries } = listTrash(options);
    const archive = archiveAccess(options);

    const lines = [];
    if (added.length > 0) {
      lines.push(`Moved ${added.length} session(s) to the deletion bin; it now holds ${entries.length}.`);
    } else {
      lines.push(`Already in the deletion bin; it holds ${entries.length} session(s).`);
    }
    for (const id of added) lines.push(`  + ${id}`);
    for (const id of already) lines.push(`  = ${id}`);

    if (archive !== undefined) {
      scheduleEach(requested, archive.archive, "archive", options);
      lines.push(
        "Archiving in the background (best effort) - if it succeeds, marked sessions hide from the list.",
        "Undo with /restore <session-id>; the built-in Unarchive alone leaves the id in the bin.",
      );
    } else {
      lines.push(ARCHIVE_UNAVAILABLE);
    }

    lines.push("", HOST_CLEANUP, `Bin file: ${file}`);
    return { kind: "success", text: lines.join("\n") };
  } catch (error) {
    return failure(error);
  }
}

async function restoreAll(options) {
  const { entries, file } = listTrash(options);
  const ids = entries.map(entryId);
  if (ids.length === 0) {
    return { kind: "success", text: `The deletion bin is empty.\nBin file: ${file}` };
  }

  const { removed, entries: left } = removeFromTrash(ids, options);
  const archive = archiveAccess(options);
  const lines = [
    `Removed ${removed.length} session(s) from the deletion bin; it now holds ${left.length}.`,
  ];
  for (const id of removed) lines.push(`  - ${id}`);
  if (archive !== undefined) {
    scheduleEach(ids, archive.unarchive, "unarchive", options);
    lines.push("Unarchiving in the background (best effort).");
  } else {
    lines.push(ARCHIVE_UNAVAILABLE);
  }
  lines.push(`Bin file: ${file}`);
  return { kind: "success", text: lines.join("\n") };
}

/**
 * `/restore` takes the current chat out of the bin only; `/restore <id>...`
 * removes explicit ids and unarchives them in the background; `/restore all`
 * empties the bin and unarchives every removed id. The current chat is
 * deliberately not unarchived: an archived session cannot run a command.
 */
export async function runRestoreCommand(invocation, options = {}) {
  const args = splitArgs(invocation.rawInput);
  try {
    const first = args[0]?.toLowerCase();
    if (first === "list") {
      const { entries, file } = listTrash(options);
      return renderList(entries, file);
    }
    if (first === "all") {
      if (args.length > 1) return { kind: "error", text: USAGE };
      return restoreAll(options);
    }

    const explicit = args.length > 0;
    const ids = explicit ? [...new Set(args)] : [currentSessionId(invocation)];
    const { removed, missing, entries, file } = removeFromTrash(ids, options);
    const archive = archiveAccess(options);

    const lines = [];
    if (removed.length > 0) {
      lines.push(`Removed ${removed.length} session(s) from the deletion bin; it now holds ${entries.length}.`);
    } else {
      lines.push(`Nothing removed; the deletion bin still holds ${entries.length} session(s).`);
    }
    for (const id of removed) lines.push(`  - ${id}`);
    for (const id of missing) lines.push(`  ? ${id} was not in the bin`);

    if (explicit) {
      if (archive !== undefined) {
        scheduleEach(ids, archive.unarchive, "unarchive", options);
        lines.push("Unarchiving in the background (best effort).");
      } else {
        lines.push(ARCHIVE_UNAVAILABLE);
      }
    } else {
      lines.push(
        "The current chat was not unarchived: archived chats cannot run commands.",
        "Use /restore <session-id> from another chat to bring an archived session back.",
      );
    }

    lines.push(`Bin file: ${file}`);
    return { kind: "success", text: lines.join("\n") };
  } catch (error) {
    return failure(error);
  }
}

/** Human-readable bin path, used by the CLI and by diagnostics. */
export function describeBin(options = {}) {
  return trashFilePath(options);
}