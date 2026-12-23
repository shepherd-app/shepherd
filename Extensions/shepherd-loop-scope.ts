// A Shepherd loop step's MCP scope. A Goal loop names the MCP servers it reads and acts on; its step
// threads get only those, and their write tools only in the steps the loop allows (Build and Reflect,
// after Pick, by default). Loaded after pi's MCP (`-e builtin:mcp`) for step threads alone, with the
// scope in SHEPHERD_LOOP_MCP; inert anywhere else. Nothing here knows a service. Dependency-free.
//
// - The `mcp_servers` and `codemode` sections of the system prompt list only the loop's servers
//   (pi 1.10 lists codemode servers' namespaces in the latter, the rest in the former).
// - A call to another server's tool, or a resource tool aimed at one, is refused, codemode's included.
// - A write tool outside the allowed steps is refused. A write is a tool the loop names in
//   `writes.tools` (server/tool patterns); with none named, any tool its server doesn't mark read-only.

type Scope = { servers: string[]; writes?: { steps?: string[]; tools?: string[] } };

const RESOURCE_TOOLS = new Set(["list_mcp_resources", "list_mcp_resource_templates", "read_mcp_resource"]);

/** `mcp__<server>`, as pi's MCP names a server's namespace. */
export const namespaceOf = (server: string) => `mcp__${server.replace(/-/g, "_")}`;

/** A `server/tool` write pattern as a test on pi's tool name (`mcp__<server>__<tool>`, sanitized). */
export function writePattern(pattern: string): RegExp {
  const slash = pattern.indexOf("/");
  const name = `mcp__${pattern.slice(0, slash)}__${pattern.slice(slash + 1)}`.replace(/[^A-Za-z0-9_*]/g, "_");
  return new RegExp(`^${name.split("*").map((part) => part.replace(/[.+?^${}()|[\]\\]/g, "\\$&")).join(".*")}$`);
}

export function readScope(env: NodeJS.ProcessEnv = process.env): Scope | undefined {
  try {
    const scope = JSON.parse(env.SHEPHERD_LOOP_MCP ?? "");
    return scope && Array.isArray(scope.servers) ? scope : undefined;
  } catch {
    return undefined;
  }
}

export default function (pi) {
  const scope = readScope();
  if (!scope) return;
  const step = (process.env.SHEPHERD_LOOP_STEP ?? "").split(":")[2] ?? "";
  const allowed = new Set(scope.servers.map(namespaceOf));
  const named = scope.servers.length ? scope.servers.join(", ") : "none";
  const writeSteps: string[] = scope.writes?.steps ?? ["build", "reflect"];
  const writeTools = (scope.writes?.tools ?? []).filter((pattern) => pattern.includes("/")).map(writePattern);
  const writesHere = writeSteps.includes(step);

  // The loop's servers' lines of the section pi's MCP writes; nothing when none is left.
  const filtered = (section: unknown) => {
    if (typeof section !== "string") return undefined;
    const lines = section.split("\n").filter((line) => {
      const match = /^- (mcp__[A-Za-z0-9_]+)/.exec(line);
      return match ? allowed.has(match[1]) : !/^- … \d+ more server/.test(line);
    });
    return lines.some((line) => /^- mcp__/.test(line)) ? lines.join("\n") : undefined;
  };
  // The `codemode` section's lines for another server's namespace, and the tool declarations under
  // them, go too; Shepherd's own namespaces and the section's other lines stay.
  const filteredCodemode = (section: unknown) => {
    if (typeof section !== "string") return undefined;
    const lines = [];
    let skipping = false;
    for (const line of section.split("\n")) {
      const head = /^- (\S+)/.exec(line);
      if (head && !line.startsWith("- …")) {
        const name = head[1].replace(/:$/, "");
        skipping = name.startsWith("mcp__") && !allowed.has(name);
      }
      if (!skipping) lines.push(line);
    }
    return lines.join("\n");
  };
  pi.on("before_agent_start", (event) => {
    try {
      const sections = event?.systemPromptOptions?.sections;
      if (!sections || typeof sections !== "object") return;
      // pi's MCP writes the section in its own before_agent_start, which may run before or after this one
      // (built-ins don't load in -e order). Whatever it writes this turn goes through the filter.
      for (const [name, filter] of [["mcp_servers", filtered], ["codemode", filteredCodemode]]) {
        let value = filter(sections[name]);
        Object.defineProperty(sections, name, {
          configurable: true,
          get: () => value,
          set: (next) => { value = filter(next); },
          enumerable: true,
        });
      }
    } catch {
      // A section left whole is no reason to fail a turn; calls are still refused below.
    }
  });

  pi.on("tool_call", (event) => {
    const name = event?.toolName ?? "";
    if (RESOURCE_TOOLS.has(name)) {
      const server = event.input?.server;
      if (typeof server === "string" && allowed.has(namespaceOf(server))) return undefined;
      return { block: true, reason: `This loop step may use only the loop's MCP servers (${named}): name one of them as server.` };
    }
    if (!name.startsWith("mcp__")) return undefined;
    const tool = pi.getAllTools?.().find((candidate) => candidate.name === name);
    const namespace = tool?.namespace?.name ?? "";
    if (!allowed.has(namespace)) {
      return { block: true, reason: `${name} isn't one of this loop's MCP servers (${named}), so this step can't use it.` };
    }
    if (writesHere) return undefined;
    // A long tool name is shortened for the model; the patterns name it whole.
    const full = tool?.annotations?.shepherdFullName ?? name;
    const write = writeTools.length ? writeTools.some((pattern) => pattern.test(full)) : tool?.annotations?.readOnlyHint !== true;
    if (!write) return undefined;
    const where = writeSteps.length ? writeSteps.join(" and ") : "no step";
    return { block: true, reason: `${name} changes things outside Shepherd, and this loop runs its write tools only in ${where} ` +
      `(after Pick). Don't post, reply or update anything in this step: say in your report what should be done.` };
  });
}
