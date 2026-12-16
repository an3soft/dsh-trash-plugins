// dsh-trash host plugin: registers direct human slash commands that edit the
// deletion bin. No model message, no model tokens, no provider request.
//
// The command runtime logs `command/run` + `command/done` and renders the
// returned text as a detached notice; the handler itself is plain Node.

import { runRestoreCommand, runTrashCommand } from "./commands.js";

export const name = "dsh-trash";
export const inject = ["commands"];

const DEFAULTS = {
  /** Override the Harness home; defaults to $DSH_HOME, then ~/.dsh. */
  dshHome: undefined,
  /**
   * How long to wait after the command result before best-effort archiving.
   * The delay lets the user read the bin result before a current chat hides;
   * 0 archives on the next timer tick.
   */
  archiveDelayMs: 2000,
};

/** Validate the profile config so a typo fails at load, not at the first command. */
export function normalizeConfig(raw = {}) {
  if (raw === null || typeof raw !== "object" || Array.isArray(raw)) {
    throw new TypeError("dsh-trash: config must be a mapping");
  }
  const config = { ...DEFAULTS };
  for (const [key, value] of Object.entries(raw)) {
    if (value === undefined) continue;
    if (!Object.hasOwn(DEFAULTS, key)) {
      throw new Error(`dsh-trash: unknown config key: ${key}`);
    }
    config[key] = value;
  }
  if (config.dshHome !== undefined) {
    if (typeof config.dshHome !== "string" || config.dshHome.trim().length === 0) {
      throw new Error("dsh-trash: dshHome must be a nonempty string");
    }
  }
  if (
    !Number.isInteger(config.archiveDelayMs) ||
    config.archiveDelayMs < 0 ||
    config.archiveDelayMs > 60000
  ) {
    throw new Error("dsh-trash: archiveDelayMs must be an integer between 0 and 60000");
  }
  return config;
}

function options(config) {
  return {
    ...(config.dshHome === undefined ? {} : { dshHome: config.dshHome }),
    archiveDelayMs: config.archiveDelayMs,
  };
}

/**
 * Optional archive adapter over the Workspace registry. The registry is not a
 * hard injection: profiles without workspace support still get the bin-only
 * behavior. `stopActivity` is deliberate - `/trash` is a deletion intent, and
 * the archive set is what hides the session immediately.
 */
function archiveAccess(ctx) {
  let registry;
  try {
    registry = typeof ctx.get === "function" ? ctx.get("workspaceRegistry") : undefined;
  } catch {
    registry = undefined;
  }
  if (
    registry === undefined ||
    registry === null ||
    typeof registry.archiveSession !== "function" ||
    typeof registry.unarchiveSession !== "function"
  ) {
    return undefined;
  }
  return {
    archive: (id) => registry.archiveSession(id, { stopActivity: true }),
    unarchive: (id) => registry.unarchiveSession(id),
  };
}

/** Register the two commands for every composed interactive command adapter. */
export function apply(ctx, rawConfig = {}) {
  const config = normalizeConfig(rawConfig);
  const storeOptions = options(config);

  ctx.commands.register({
    name: "trash",
    description: "Mark chat sessions for deletion and hide them as archived",
    input: { hint: "[list | <session-id> ...]" },
    handler: (invocation) =>
      runTrashCommand(invocation, { ...storeOptions, archive: archiveAccess(ctx) }),
  });

  ctx.commands.register({
    name: "restore",
    description: "Take chat sessions out of the deletion bin and unarchive them",
    input: { hint: "[list | <session-id> ...]" },
    handler: (invocation) =>
      runRestoreCommand(invocation, { ...storeOptions, archive: archiveAccess(ctx) }),
  });
}