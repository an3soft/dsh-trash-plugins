#!/usr/bin/env node
// Standalone, model-free entry point for the same bin the plugin edits.
// Useful from a terminal or `docker exec`, when no chat turn should be spent.

import {
  TrashStoreError,
  addToTrash,
  entryId,
  listTrash,
  removeFromTrash,
  trashFilePath,
} from "../lib/store.js";

const USAGE = `Usage: dsh-trash <command> [options]

Commands:
  add <session-id>...      mark sessions for later deletion
  add --current            mark $DSH_SESSION_ID (the current chat shell)
  list                     show the bin
  restore <session-id>...  take sessions out of the bin
  restore all              empty the bin (no archive change)
  restore --current        take $DSH_SESSION_ID out
  path                     print the bin file path

Options:
  --home <dir>   override the Harness home (default: $DSH_HOME, then ~/.dsh)
  -h, --help     show this help

This tool edits only trash.json and never deletes anything; it does not
archive sessions. Use /trash in the Harness UI for bin + archive. Host cleanup
stays a separate, explicit step: Clear-DshSessions.ps1.`;

function parse(argv) {
  const rest = [];
  let home;
  for (let index = 0; index < argv.length; index += 1) {
    const arg = argv[index];
    if (arg === "--home") {
      home = argv[index + 1];
      if (home === undefined) throw new TrashStoreError("--home requires a directory");
      index += 1;
    } else if (arg.startsWith("--home=")) {
      home = arg.slice("--home=".length);
    } else {
      rest.push(arg);
    }
  }
  return { home, rest };
}

function expandCurrent(ids) {
  const expanded = [];
  for (const id of ids) {
    if (id !== "--current") {
      expanded.push(id);
      continue;
    }
    const current = process.env.DSH_SESSION_ID;
    if (typeof current !== "string" || current.length === 0) {
      throw new TrashStoreError("--current needs $DSH_SESSION_ID in this shell");
    }
    expanded.push(current);
  }
  return expanded;
}

function main(argv) {
  const { home, rest } = parse(argv);
  const options = home === undefined ? {} : { dshHome: home };
  const [command, ...args] = rest;

  if (command === undefined || command === "-h" || command === "--help" || command === "help") {
    console.log(USAGE);
    return 0;
  }

  if (command === "path") {
    console.log(trashFilePath(options));
    return 0;
  }

  if (command === "list") {
    const { entries, file } = listTrash(options);
    console.log(`${entries.length} session(s) in ${file}`);
    for (const entry of entries) {
      const addedAt = typeof entry.addedAt === "string" ? `\t${entry.addedAt}` : "";
      console.log(`${entryId(entry)}${addedAt}`);
    }
    return 0;
  }

  if (command === "restore" && args.length === 1 && args[0].toLowerCase() === "all") {
    const { entries, file } = listTrash(options);
    if (entries.length === 0) {
      console.log(`bin is empty: ${file}`);
      return 0;
    }
    const ids = entries.map(entryId);
    const { removed, entries: left } = removeFromTrash(ids, options);
    console.log(`removed=${removed.length} total=${left.length}`);
    console.log(`bin=${file}`);
    for (const id of removed) console.log(`  - ${id}`);
    return 0;
  }

  if (command === "add" || command === "restore") {
    if (args.length === 0) throw new TrashStoreError(`dsh-trash ${command}: name at least one session id`);
    const ids = expandCurrent(args);
    if (command === "add") {
      const { added, already, entries, file } = addToTrash(ids, options);
      console.log(`added=${added.length} already=${already.length} total=${entries.length}`);
      console.log(`bin=${file}`);
      for (const id of added) console.log(`  + ${id}`);
      for (const id of already) console.log(`  = ${id}`);
    } else {
      const { removed, missing, entries, file } = removeFromTrash(ids, options);
      console.log(`removed=${removed.length} missing=${missing.length} total=${entries.length}`);
      console.log(`bin=${file}`);
      for (const id of removed) console.log(`  - ${id}`);
      for (const id of missing) console.log(`  ? ${id} was not in the bin`);
    }
    return 0;
  }

  throw new TrashStoreError(`Unknown command: ${command}\n\n${USAGE}`);
}

try {
  process.exitCode = main(process.argv.slice(2));
} catch (error) {
  const message = error instanceof Error ? error.message : String(error);
  console.error(`dsh-trash: ${message}`);
  process.exitCode = 1;
}