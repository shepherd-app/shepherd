// Shepherd: event-driven observation of skill sources, never a recursive repo/home watch.
import { watch, statSync, lstatSync, readlinkSync, realpathSync, readdirSync, readFileSync } from "node:fs";
import { resolve, dirname, basename, join, relative, sep } from "node:path";

const ignoreFiles = new Set([".gitignore", ".ignore", ".fdignore"]);

// Keep rules anchored at their declaring directory. Only the ignore matcher is
// provided by the engine; watching never needs access to Pi's package internals.
function addWatchRules(matcher, directory, root) {
    const prefix = relative(root, directory);
    for (const name of ignoreFiles) {
        let text;
        try { text = readFileSync(join(directory, name), "utf8"); }
        catch (error) {
            if (error.code === "ENOENT") continue;
            throw error;
        }
        for (const line of text.split(/\r?\n/)) {
            if (!line.trim() || line.trimStart().startsWith("#")) continue;
            const negate = line.startsWith("!") ? "!" : "";
            const rule = line.slice(negate.length).replace(/^\//, "");
            matcher.add(negate + (prefix ? prefix + "/" : "") + rule);
        }
    }
}

export function watchSkillPaths(paths, changed, failed, ignore) {
    if (typeof ignore !== "function") throw new TypeError("Skill observation requires an ignore matcher");
    const watchers = new Map();
    let stopped = false;
    let pending;
    const stat = path => { try { return statSync(path); } catch { return undefined; } };
    // An independently supplied descendant remains a source even when discovery
    // under its ancestor stops at SKILL.md. Reconcile deduplicates shared watches.
    const roots = [...new Set(paths.map(path => resolve(path)))];
    const invalidate = () => {
        if (stopped || pending) return;
        // Coalesce one filesystem event batch, not a polling or refresh delay.
        pending = setImmediate(() => {
            pending = undefined;
            if (stopped) return;
            reconcile();
            changed();
        });
    };
    function reconcile() {
        const wanted = new Map();
        const seen = new Set();
        const visitedSources = new Set();
        function shallow(path, name) {
            const key = `parent:${path}`;
            if (!wanted.has(key)) wanted.set(key, { path, recursive: false, names: new Set() });
            wanted.get(key).names.add(name);
        }
        function source(path, hops = 0) {
            if (hops > 40) return;
            path = resolve(path);
            if (visitedSources.has(path)) return;
            visitedSources.add(path);
            // A symlink in an ancestor (for example .shepherd -> another folder) can be
            // retargeted without changing the watched directory's old inode.
            const ancestors = [];
            for (let parent = dirname(path); dirname(parent) !== parent; parent = dirname(parent)) ancestors.unshift(parent);
            for (const ancestor of ancestors) {
                try {
                    if (!lstatSync(ancestor).isSymbolicLink()) continue;
                    shallow(dirname(ancestor), basename(ancestor));
                    source(resolve(dirname(ancestor), readlinkSync(ancestor), relative(ancestor, path)), hops + 1);
                    return;
                } catch {}
            }
            // An absent source needs only its nearest existing ancestor and the next segment.
            let parent = dirname(path);
            while (!stat(parent)?.isDirectory() && dirname(parent) !== parent) parent = dirname(parent);
            if (stat(parent)?.isDirectory()) shallow(parent, relative(parent, path).split(sep)[0]);
            try {
                if (lstatSync(path).isSymbolicLink()) {
                    source(resolve(dirname(path), readlinkSync(path)), hops + 1);
                    return;
                }
            } catch {}
            const info = stat(path);
            if (!info) return;
            // Directory event streams can start asynchronously on macOS. A
            // separately supplied file (or skill directory) needs its own inode
            // watch: its ancestors may intentionally stop at another SKILL.md.
            // Keep the parent watch too for deletion and atomic replacement.
            function direct(file) {
                wanted.set(`file:${file}`, { path: file, recursive: false, names: new Set([basename(file)]) });
            }
            if (info.isFile()) return direct(path);
            if (!info.isDirectory()) return;
            let canonical;
            try { canonical = realpathSync(path); } catch { return; }
            if (seen.has(canonical)) return;
            seen.add(canonical);
            const ignores = ignore();
            wanted.set(`tree:${canonical}`, { path: canonical, recursive: true, ignores });
            if (canonical !== path) {
                // Watch target deletion/recreation independently of the link's own parent.
                let targetParent = dirname(canonical);
                shallow(targetParent, basename(canonical));
            }
            // Native recursive watching does not follow directory symlinks. Add their targets,
            // with canonical cycle detection, but traverse only a skill source's directories.
            function links(directory) {
                try { addWatchRules(ignores, directory, canonical); }
                catch (error) { failed(error); return; }
                // Pi stops discovery at an included SKILL.md. Reference links in its
                // contents are not additional skill sources and must not be followed.
                const skill = join(directory, "SKILL.md");
                if (stat(skill)?.isFile() && !ignores.ignores(relative(canonical, skill))) {
                    // A newly included symlink target may contain nested skills.
                    // Its recursive event stream may not be ready for the first edit.
                    if (directory === canonical || hops > 0) direct(skill);
                    return;
                }
                let entries;
                try { entries = readdirSync(directory, { withFileTypes: true }); } catch { return; }
                for (const entry of entries) {
                    if (entry.name.startsWith(".") || entry.name === "node_modules") continue;
                    const child = join(directory, entry.name);
                    const isDirectory = entry.isDirectory() || (entry.isSymbolicLink() && stat(child)?.isDirectory() !== false);
                    if (ignores.ignores(relative(canonical, child) + (isDirectory ? "/" : ""))) continue;
                    if (entry.isSymbolicLink()) {
                        source(child);
                    } else if (entry.isDirectory()) links(child);
                }
            }
            links(canonical);
        }
        for (const root of roots) source(root);
        for (const [key, entry] of watchers) {
            if (!wanted.has(key)) { entry.watcher.close(); watchers.delete(key); }
        }
        function discovers(spec, filename) {
            if (!filename) return true;
            const parts = String(filename).split(sep);
            if (ignoreFiles.has(parts.at(-1))) return true;
            const candidate = join(spec.path, String(filename));
            if (spec.ignores.ignores(String(filename) + (stat(candidate)?.isDirectory() ? "/" : ""))) return false;
            let directory = spec.path;
            for (let index = 0; index < parts.length; index++) {
                if (parts[index].startsWith(".") || parts[index] === "node_modules") return false;
                const skill = join(directory, "SKILL.md");
                if (stat(skill)?.isFile() && !spec.ignores.ignores(relative(spec.path, skill))) return index === parts.length - 1 && parts[index] === "SKILL.md";
                directory = join(directory, parts[index]);
            }
            return true;
        }
        for (const [key, spec] of wanted) {
            const info = stat(spec.path);
            spec.identity = `${info?.dev}:${info?.ino}`;
            const existing = watchers.get(key);
            if (existing?.spec.identity === spec.identity) { existing.spec = spec; continue; }
            if (existing) { existing.watcher.close(); watchers.delete(key); }
            try {
                const entry = { spec, watcher: undefined };
                entry.watcher = watch(spec.path, { recursive: spec.recursive, persistent: false }, (_event, filename) => {
                    if (stopped || watchers.get(key) !== entry) return;
                    if (entry.spec.recursive ? discovers(entry.spec, filename) : !filename || entry.spec.names.has(String(filename).split(sep)[0])) {
                        // A rename may be a file save, not replacement of the
                        // watched root. Reconcile reopens changed inodes only.
                        invalidate();
                    }
                });
                entry.watcher.on("error", error => {
                    if (stopped || watchers.get(key) !== entry) return;
                    entry.watcher.close(); watchers.delete(key);
                    failed(error); // no polling fallback; another source event can re-establish it
                });
                watchers.set(key, entry);
            } catch (error) {
                // A concurrent rename already invalidated this source via its parent.
                if (error.code !== "ENOENT" || !key.startsWith("file:")) failed(error);
            }
        }
    }
    reconcile();
    return () => {
        stopped = true;
        if (pending) clearImmediate(pending);
        for (const { watcher } of watchers.values()) watcher.close();
        watchers.clear();
    };
}
