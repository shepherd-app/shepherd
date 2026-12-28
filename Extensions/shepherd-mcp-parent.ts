// @ts-nocheck -- loaded by pi/jiti; this project intentionally has no Node TS workspace.
// Shepherd's subproject MCP extension (Settings ▸ Projects, parents and subprojects): a project inside another
// project's folder shares the parent's MCP servers. pi reads project MCP files only in the folder it runs in, so this reads the
// parent's files, the folder Shepherd names in SHEPHERD_PARENT_PROJECT, and registers their servers for the session with
// pi.registerMcpServer. The subproject's own MCP files and the user's `mcp.json` are pi's own configuration, which wins
// over a registered server of the same name, so the subproject's own entry overrides the parent's.
//
// A space's configuration always loads (adding a space is the decision to run it). The home folder is never a parent:
// its `.pi` is the user's own pi. It runs no server, speaks no MCP and writes nothing. For an owned worktree, the host
// names SHEPHERD_MCP_OWNING_SPACE and binds it to the exact SHEPHERD_MCP_WORKTREE_CWD; the worktree stands in the owning
// space's folder, so a parent that holds the owning space shares with it as it would with the space itself.
//
// A subproject also loads the parent's skills (its `.shepherd` and `.agents` skill folders) and prompt templates (its
// `.shepherd` prompt folder) through resources_discover, after its own, so the subproject's own of the same name wins.
// A project's `.pi` folders are standalone pi's and are never read here.
// SHEPHERD_PARENT_EXCLUDE, JSON `{"mcp":[…],"skills":[…],"prompts":[…]}`, names the parent servers, skills and templates the
// subproject turned off for itself (Settings ▸ Spaces); they are never registered. The parent's extensions can't load this
// late: Shepherd passes them to pi with `-e` at launch (`ProjectSettingsStore.inheritance`).
//
// Inert unless SHEPHERD_PARENT_PROJECT is set. Nothing throws into pi.
import * as fs from "node:fs";
import * as path from "node:path";
import * as os from "node:os";
import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";

/** A parent's servers and skills apply unless it is the home folder (pi's own global config). */
function trusted(parent: string): boolean {
  return fs.realpathSync(parent) !== fs.realpathSync(os.homedir());
}

function isObject(value: unknown): value is Record<string, unknown> {
  return !!value && typeof value === "object" && !Array.isArray(value);
}

function projectServers(root: string): Record<string, unknown> {
  const servers: Record<string, unknown> = {};
  try {
    const parsed = JSON.parse(fs.readFileSync(path.join(root, ".shepherd", "mcp.json"), "utf8"));
    if (isObject(parsed) && isObject(parsed.mcpServers)) Object.assign(servers, parsed.mcpServers);
  } catch { /* Missing or invalid files contribute no servers. */ }
  return servers;
}

/** The parent's `.shepherd/mcp.json` servers. */
export function parentServers(parent: string | undefined, cwd: string): Record<string, unknown> {
  const root = parentRoot(parent, cwd);
  return root ? projectServers(root) : {};
}

/** The parent holds the subproject, never the other way round, and a project is not its own parent. */
function parentRoot(parent: string | undefined, cwd: string): string | undefined {
  if (!parent || !path.isAbsolute(parent)) return undefined;
  const root = path.resolve(parent);
  const here = path.resolve(cwd);
  return here === root || !here.startsWith(root + path.sep) ? undefined : root;
}

/** The parent's skill folders, each holding a SKILL.md, by folder name, minus `excluded`. Linked folders are skipped. */
export function parentSkills(parent: string | undefined, cwd: string, excluded: string[] = []): string[] {
  const root = parentRoot(parent, cwd);
  if (!root) return [];
  const found: string[] = [];
  for (const base of [".shepherd", ".agents"]) {
    const folder = path.join(root, base, "skills");
    let names: string[] = [];
    try {
      if (fs.lstatSync(folder).isSymbolicLink()) continue;
      names = fs.readdirSync(folder).sort();
    } catch { continue; }
    for (const name of names) {
      if (name.startsWith(".") || excluded.includes(name)) continue;
      const dir = path.join(folder, name);
      try {
        if (fs.lstatSync(dir).isDirectory() && fs.lstatSync(path.join(dir, "SKILL.md")).isFile()) found.push(dir);
      } catch { /* Not a skill folder. */ }
    }
  }
  return found;
}

/** The parent's prompt templates (slash commands), `<name>.md` directly in its `.shepherd` prompt folder, minus `excluded` names. */
export function parentPrompts(parent: string | undefined, cwd: string, excluded: string[] = []): string[] {
  const root = parentRoot(parent, cwd);
  if (!root) return [];
  const found: string[] = [];
  const folder = path.join(root, ".shepherd", "prompts");
  let names: string[] = [];
  try {
    if (fs.lstatSync(folder).isSymbolicLink()) return found;
    names = fs.readdirSync(folder).sort();
  } catch { return found; }
  for (const name of names) {
    if (name.startsWith(".") || !name.endsWith(".md") || excluded.includes(name.slice(0, -3))) continue;
    try {
      if (fs.lstatSync(path.join(folder, name)).isFile()) found.push(path.join(folder, name));
    } catch { /* Gone since the listing. */ }
  }
  return found;
}

/** The names SHEPHERD_PARENT_EXCLUDE turns off; anything malformed turns nothing off. */
export function exclusions(value: string | undefined): { mcp: string[]; skills: string[]; prompts: string[] } {
  try {
    const parsed = JSON.parse(value ?? "{}");
    const names = (list: unknown) => (Array.isArray(list) ? list.filter((name) => typeof name === "string") : []);
    return { mcp: names(parsed?.mcp), skills: names(parsed?.skills), prompts: names(parsed?.prompts) };
  } catch {
    return { mcp: [], skills: [], prompts: [] };
  }
}

/** The host's owning-space grant is bound to one canonical checkout, never arbitrary sibling folders. */
export function owningSpaceServers(owner: string | undefined, checkout: string | undefined, cwd: string): Record<string, unknown> {
  if (!owner || !checkout || !path.isAbsolute(owner) || !path.isAbsolute(checkout)) return {};
  try {
    const here = fs.realpathSync(cwd);
    const root = fs.realpathSync(owner);
    const home = fs.realpathSync(os.homedir());
    if (here !== fs.realpathSync(checkout) || here === root || here === home || root === home || root === path.parse(root).root) return {};
    return projectServers(root);
  } catch {
    return {};
  }
}

/**
 * Where a session stands for its parent: an owned worktree stands in its owning space's folder, so the
 * space that holds that folder is still its parent; anything else stands where it runs.
 */
export function standsIn(owner: string | undefined, checkout: string | undefined, cwd: string): string {
  if (!owner || !checkout || !path.isAbsolute(owner) || !path.isAbsolute(checkout)) return cwd;
  try {
    return fs.realpathSync(cwd) === fs.realpathSync(checkout) ? path.resolve(owner) : cwd;
  } catch {
    return cwd;
  }
}

export default function shepherdMcpParent(pi: ExtensionAPI) {
  const parent = process.env.SHEPHERD_PARENT_PROJECT;
  const owner = process.env.SHEPHERD_MCP_OWNING_SPACE;
  const checkout = process.env.SHEPHERD_MCP_WORKTREE_CWD;
  if (!parent && !owner) return;
  const excluded = exclusions(process.env.SHEPHERD_PARENT_EXCLUDE);
  let cwd: string | undefined;
  const registered = new Map<string, string>();
  const watchers = new Map<string, fs.FSWatcher>();
  let debounce: NodeJS.Timeout | undefined;
  if (parent) {
    pi.on("resources_discover", (event) => {
      try {
        const here = standsIn(owner, checkout, event.cwd);
        const skillPaths = parentSkills(parent, here, excluded.skills);
        const promptPaths = parentPrompts(parent, here, excluded.prompts);
        if ((skillPaths.length === 0 && promptPaths.length === 0) || !trusted(parent)) return;
        return { skillPaths, promptPaths };
      } catch {
        return;
      }
    });
  }

  const desiredServers = (sessionCwd: string): Record<string, unknown> => {
    const owned = owner ? owningSpaceServers(owner, checkout, sessionCwd) : {};
    const inherited = parentServers(parent, standsIn(owner, checkout, sessionCwd));
    for (const name of excluded.mcp) delete inherited[name];
    // The owning space's own server of a name wins over its parent's, as a subproject's does.
    const servers = { ...inherited, ...owned };
    if (Object.keys(owned).length > 0 && !trusted(owner!)) return {};
    if (Object.keys(inherited).length > 0 && !trusted(parent!)) return {};
    const normalized: Record<string, unknown> = {};
    for (const [name, entry] of Object.entries(servers)) {
      if (!isObject(entry)) continue;
      try {
        // Owned worktrees never execute relative server scripts from unapproved branch files.
        // Descendant subprojects retain their existing session-relative behavior.
        let config = entry;
        if (name in owned && typeof entry.command === "string" && (entry.cwd === undefined || typeof entry.cwd === "string")) {
          let serverCwd = entry.cwd ?? ".";
          if (serverCwd === "~") serverCwd = os.homedir();
          else if (serverCwd.startsWith("~/")) serverCwd = path.join(os.homedir(), serverCwd.slice(2));
          config = { ...entry, cwd: path.resolve(fs.realpathSync(owner!), serverCwd) };
        }
        normalized[name] = config;
      } catch {
        // A broken owner path contributes no server; other inherited entries still register.
      }
    }
    return normalized;
  };

  const reconcile = () => {
    if (!cwd) return;
    try {
      const next = desiredServers(cwd);
      const encoded = new Map(Object.entries(next).map(([name, config]) => [name, JSON.stringify(config)]));
      for (const [name, previous] of registered) {
        if (encoded.get(name) === previous) continue;
        try { pi.unregisterMcpServer(name); } catch { /* pi may already have removed it. */ }
        registered.delete(name);
      }
      for (const [name, config] of Object.entries(next)) {
        const value = encoded.get(name)!;
        if (registered.get(name) === value) continue;
        try {
          pi.registerMcpServer(name, config);
          registered.set(name, value);
        } catch {
          // pi refuses one name or config without preventing the other servers from loading.
        }
      }
    } catch {
      // Nothing from the parent or owning space reaches pi on an error.
    }
  };

  const closeWatchers = () => {
    if (debounce) clearTimeout(debounce);
    debounce = undefined;
    for (const watcher of watchers.values()) watcher.close();
    watchers.clear();
  };

  const watchOwner = () => {
    if (!owner || !checkout) return;
    let root: string;
    try { root = fs.realpathSync(owner); } catch { return; }
    const shepherd = path.join(root, ".shepherd");
    const watch = (folder: string, matches: (name: string | undefined) => boolean) => {
      if (watchers.has(folder)) return;
      try {
        const watcher = fs.watch(folder, (_event, filename) => {
          const name = filename == null ? undefined : String(filename);
          if (!matches(name)) return;
          refreshWatches();
          if (debounce) clearTimeout(debounce);
          debounce = setTimeout(() => { debounce = undefined; reconcile(); }, 80);
          debounce.unref?.();
        });
        watcher.on("error", () => {
          watcher.close();
          watchers.delete(folder);
        });
        watcher.unref?.();
        watchers.set(folder, watcher);
      } catch { /* The saved directory may not exist until the person adds the first server. */ }
    };
    watch(root, (name) => name === undefined || name === ".shepherd");
    watch(shepherd, (name) => name === undefined || name.startsWith("mcp.json"));
  };

  const refreshWatches = () => {
    if (!owner) return;
    try {
      const shepherd = path.join(fs.realpathSync(owner), ".shepherd");
      if (fs.statSync(shepherd).isDirectory() && !watchers.has(shepherd)) watchOwner();
    } catch { /* A missing or replaced owner folder cannot add servers. */ }
  };

  pi.on("session_start", (_event, ctx) => {
    try {
      cwd = ctx.cwd;
      watchOwner();
      reconcile();
    } catch {
      // Nothing of this reaches pi.
    }
  });
  pi.on("session_shutdown", closeWatchers);
}
