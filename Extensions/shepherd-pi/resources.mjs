// The host owns project approval, the Pi home, skill exclusions and refresh timing.
// This adapter only translates those choices into Pi's public resource APIs.
import { existsSync } from "node:fs";
import { homedir } from "node:os";
import { dirname, isAbsolute, join, resolve } from "node:path";
export { watchSkillPaths } from "./resource-watch.mjs";

function absolute(path, base) {
    return path === "~" || path.startsWith("~/") ? join(homedir(), path.slice(1)) : resolve(base, path);
}

function watchRoots(options, settings) {
    const { cwd, agentDir, noSkills, noPromptTemplates } = options;
    const paths = new Set();
    const userAgents = join(homedir(), ".agents", "skills");
    function add(base, entries, kind) {
        paths.add(join(base, kind));
        for (const entry of entries ?? []) {
            // ! is a Pi resource exclusion, not a command-valued credential.
            if (!/^[!+-]|[*?]/.test(entry)) paths.add(absolute(entry, base));
        }
    }
    const global = settings.getGlobalSettings();
    if (!noSkills) {
        add(agentDir, global.skills, "skills");
        // PiHome excludes personal agent skills via an absolute glob.
        if (!global.skills?.some(rule => rule.replace(/\\/g, "") === `!${userAgents}/**`)) paths.add(userAgents);
    }
    if (!noPromptTemplates) add(agentDir, global.prompts, "prompts");
    if (settings.isProjectTrusted()) {
        const project = settings.getProjectSettings();
        const base = join(cwd, ".shepherd");
        if (!noPromptTemplates) add(base, project.prompts, "prompts");
        if (!noSkills) {
            add(base, project.skills, "skills");
            for (let dir = cwd; ; dir = dirname(dir)) {
                const agents = join(dir, ".agents", "skills");
                if (agents !== userAgents) paths.add(agents);
                if (existsSync(join(dir, ".git")) || dirname(dir) === dir) break;
            }
        }
    }
    return paths;
}

// Automatic and local sources may appear or disappear. Resolve these against an
// immutable snapshot, not settings.json. No packages (or package installs) here.
function localDiscovery(sdk, { cwd, agentDir }, settings) {
    const snapshots = {};
    for (const [scope, { skills, prompts }] of Object.entries({
        global: settings.getGlobalSettings(), project: settings.getProjectSettings(),
    })) snapshots[scope] = JSON.stringify({ skills, prompts });
    const settingsManager = sdk.SettingsManager.fromStorage({
        withLock(scope, read) { read(snapshots[scope]); },
    }, { projectTrusted: settings.isProjectTrusted() });
    return new sdk.DefaultPackageManager({ cwd, agentDir, settingsManager });
}

function enabled(resources) {
    return resources.filter(entry => entry.enabled);
}

function explicit(paths, cwd) {
    return (paths ?? []).map(path => ({
        path: absolute(path, cwd), metadata: { source: "local", scope: "temporary", origin: "top-level" },
    }));
}

// extendResources records metadata per search root. Pi gives explicit CLI
// files their containing directory instead, including nested skills.
function explicitBase(entry) {
    const info = entry.sourceInfo;
    return info?.source === "local" && info.scope === "temporary" && !info.baseDir
        ? { ...entry, sourceInfo: { ...info, baseDir: dirname(entry.filePath) } }
        : entry;
}

function instruction(entry) {
    // A discovered skill directory is one instruction, not an additional
    // search root: its reference documents must not become skills.
    const { path, metadata } = entry;
    if ((metadata.origin === "package" || metadata.source === "auto") && existsSync(join(path, "SKILL.md"))) {
        return { path: join(path, "SKILL.md"), metadata };
    }
    return entry;
}

export function createResources(sdk, options) {
    const { cwd, agentDir, projectTrusted = false } = options;
    // PI_PACKAGE_DIR and PI_CODING_AGENT_DIR are set by the launcher *before*
    // importing Pi. Never let an incomplete launch reach standalone Pi defaults.
    if (sdk.CONFIG_DIR_NAME !== ".shepherd" || !isAbsolute(cwd) || !isAbsolute(agentDir) ||
        !isAbsolute(process.env.PI_CODING_AGENT_DIR ?? "") || resolve(sdk.getAgentDir()) !== resolve(agentDir) ||
        resolve(agentDir) === join(homedir(), ".pi", "agent") || typeof projectTrusted !== "boolean") {
        throw new Error("Shepherd Pi resource isolation is not configured");
    }
    const settingsManager = sdk.SettingsManager.create(cwd, agentDir, { projectTrusted });
    const extraSkills = explicit(options.additionalSkillPaths, cwd);
    const extraPrompts = explicit(options.additionalPromptTemplatePaths, cwd);

    class Resources extends sdk.DefaultResourceLoader {
        #text;
        #local;
        #paths;
        #cli;
        #packages;
        #extensions;
        #generation = 0;

        async reload() {
            // Only a full reload loads extensions (including inline factories),
            // themes, settings and context. The host already decided trust.
            this.#generation++;
            await super.reload();
            this.#text = undefined;
            this.#extensions = { skills: [], prompts: [] };
            this.#local = localDiscovery(sdk, options, settingsManager);
            this.#paths = watchRoots(options, settingsManager);
            const manager = new sdk.DefaultPackageManager({ cwd, agentDir, settingsManager });
            const sources = options.additionalExtensionPaths ?? [];
            const cli = await manager.resolveExtensionSources(sources, { temporary: true });
            const hasPackages = settingsManager.getGlobalSettings().packages?.length || settingsManager.getProjectSettings().packages?.length;
            const all = hasPackages ? await manager.resolve(async () => "skip") : { skills: [], prompts: [] };
            this.#cli = { skills: enabled(cli.skills), prompts: enabled(cli.prompts) };
            this.#packages = {};
            for (const kind of ["skills", "prompts"]) {
                const off = kind === "skills" ? options.noSkills : options.noPromptTemplates;
                this.#packages[kind] = off ? [] : enabled(all[kind]).filter(entry => entry.metadata.origin === "package");
                for (const entry of [...this.#cli[kind], ...this.#packages[kind]]) this.#paths.add(entry.path);
            }
            for (const entry of [...extraSkills, ...extraPrompts]) this.#paths.add(entry.path);
        }

        extendResources(paths) {
            this.#generation++;
            this.#extensions.skills.push(...(paths.skillPaths ?? []));
            this.#extensions.prompts.push(...(paths.promptPaths ?? []));
            for (const entry of [...this.#extensions.skills, ...this.#extensions.prompts]) this.#paths.add(absolute(entry.path, cwd));
            if (!this.#text) return super.extendResources(paths);
            this.#text.extendResources({ skillPaths: paths.skillPaths, promptPaths: paths.promptPaths });
            if (paths.themePaths) super.extendResources({ themePaths: paths.themePaths });
        }

        getSkills() {
            if (!this.#text) return super.getSkills();
            const result = this.#text.getSkills();
            return { ...result, skills: result.skills.map(explicitBase) };
        }
        getPrompts() {
            if (!this.#text) return super.getPrompts();
            const result = this.#text.getPrompts();
            return { ...result, prompts: result.prompts.map(explicitBase) };
        }
        getSkillWatchPaths() { return [...this.#paths]; }

        async refreshSkills(session) {
            if (!session.isIdle) throw new Error("skills_busy");
            const generation = this.#generation;
            const local = await this.#local.resolve(async () => "skip");
            if (!session.isIdle || generation !== this.#generation) throw new Error("skills_busy");
            // extendResources is Pi's public parser for *only* the given paths.
            // A fresh parser also handles deletions. No reload or extension code.
            const parser = new sdk.DefaultResourceLoader({
                cwd, agentDir, settingsManager,
                skillsOverride: options.skillsOverride, promptsOverride: options.promptsOverride,
            });
            const paths = (kind, off, extra) => [
                ...this.#cli[kind], ...(off ? [] : enabled(local[kind])), ...this.#packages[kind],
                ...extra, ...this.#extensions[kind],
            ];
            parser.extendResources({
                skillPaths: paths("skills", options.noSkills, extraSkills).map(instruction),
                promptPaths: paths("prompts", options.noPromptTemplates, extraPrompts),
            });
            const contents = () => JSON.stringify([this.getSkills(), this.getPrompts()]);
            const previous = contents();
            this.#text = parser;
            const changed = previous !== contents();
            if (changed) {
                this.#generation++;
                // Public SDK operation that rebuilds the prompt with the same tools.
                session.setActiveToolsByName(session.getActiveToolNames());
            }
            return { changed };
        }
    }
    return { settingsManager, resourceLoader: new Resources({ ...options, settingsManager }) };
}

export async function refreshSkills(session) {
    return session.resourceLoader.refreshSkills(session);
}
