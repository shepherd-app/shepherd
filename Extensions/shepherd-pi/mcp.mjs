// Pi SDK boundary only. The host selects and watches sources, owns transports,
// credentials and process groups, and publishes the tools allowed for this thread.
import { spawn } from 'node:child_process';
import { mkdtemp, writeFile } from 'node:fs/promises';
import { createInterface } from 'node:readline';
import { tmpdir } from 'node:os';
import { isAbsolute, join } from 'node:path';
import { isDeepStrictEqual } from 'node:util';

function connectHost(receive, stopped, ctx) {
  const executable = process.env.SHEPHERD_MCP_EXECUTABLE;
  if (!executable || !isAbsolute(executable)) throw new Error('Missing Shepherd MCP service.');
  const child = spawn(executable, ['--thread-mcp'], { stdio: ['pipe', 'pipe', 'ignore'] });
  const output = createInterface({ input: child.stdout, crlfDelay: Infinity });
  output.on('line', line => {
    try { receive(JSON.parse(line)); } catch { stopped(); child.stdin.end(); }
  });
  child.on('error', stopped);
  child.stdin.on('error', stopped);
  child.once('close', stopped);
  child.unref();
  child.stdout.unref();
  child.stdin.unref();
  return {
    send(message) {
      if (message.registrations) message.projectTrusted = ctx.isProjectTrusted();
      child.stdin.write(JSON.stringify(message) + '\n');
    },
    close() { child.stdin.end(); }, // EOF also covers a killed Pi process.
  };
}

// mkdtemp makes the folder private to this user.
async function saveOutput(data, extension) {
  const path = join(await mkdtemp(join(tmpdir(), 'shepherd-mcp-')), 'output' + extension);
  await writeFile(path, data, { mode: 0o600, flag: 'wx' });
  return path;
}

function wholeBlock(block, server) {
  if (block.type === 'text' || block.type === 'image') return block;
  if (block.type === 'resource_link') return { type: 'text', text: JSON.stringify({ ...block, server, tool: 'read_mcp_resource' }) };
  return { type: 'text', text: JSON.stringify(block) };
}

async function resultForPi(result, server, tool, resource, nested, sdk) {
  // A script reads a nested result whole. One the model reads gets Pi's size limit and saved binary files.
  const limited = !nested && sdk;
  let content = limited
    ? await sdk.toMcpModelContent(server, { ...result, content: result.content ?? [] }, { saveOutput, readResourceTool: 'read_mcp_resource' })
    : (result.content ?? []).map(block => wholeBlock(block, server));
  if (!content.length) content.push({ type: 'text', text: JSON.stringify(result.structuredContent ?? result) });
  if (limited) ({ content } = await sdk.limitMcpContent(content, saveOutput));
  if (result.isError && !nested) throw new Error(content.map(b => b.text).filter(Boolean).join('\n') || 'MCP tool failed.');
  const details = { server, tool };
  // Scripts consume the complete MCP CallToolResult, unlike resource operations
  // where the native host supplies the resource payload separately.
  return { content, details, structuredContent: resource ? result.structuredContent : result };
}

export function mcpExtension({ connect = connectHost, directWait = 10_000, sdk } = {}) {
  return pi => {
    // `direct` is open while Direct servers may still declare tools the first prompt should have.
    let channel, generation = 0, serial = 0, ready, direct;
    const pending = new Map(), servers = new Map(), definitions = new Map(), connecting = new Map();
    const fail = 'The Shepherd MCP service stopped.';
    const nested = new Set();
    function request(message, signal) {
      if (!channel || signal?.aborted) return Promise.reject(signal?.reason ?? new Error(fail));
      const id = ++serial;
      return new Promise((resolve, reject) => {
        const abort = () => {
          pending.delete(id);
          reject(signal.reason ?? new Error('MCP call cancelled.'));
          channel?.send({ cancel: id });
        };
        pending.set(id, reply => {
          signal?.removeEventListener('abort', abort);
          if (reply.error) reject(new Error(reply.error)); else resolve(reply.result);
        });
        signal?.addEventListener('abort', abort, { once: true });
        channel.send({ ...message, id });
      });
    }
    function update(rows, resources) {
      const keep = new Set();
      servers.clear();
      for (const server of resources ? [...rows, resources] : rows) {
        if (server !== resources) servers.set(server.name, server);
        if (server.connecting && !connecting.has(server.revision)) {
          const wait = Promise.withResolvers();
          connecting.set(server.revision, wait);
          pi.registerPendingNamespace(server.namespace, wait.promise);
        }
        for (const tool of server.tools ?? []) {
          const name = tool.name;
          keep.add(name);
          // Swift encodes dictionaries in no particular order. A republished snapshot
          // must not invalidate a pending SDK call if its schema and revision are unchanged.
          const key = [server.revision, tool];
          if (isDeepStrictEqual(definitions.get(name)?.key, key)) continue;
          // Scripts get the whole CallToolResult, so the server's schema describes only its structuredContent.
          const outputSchema = sdk && tool.outputSchema ? sdk.createMcpResultSchema(tool.outputSchema) : tool.outputSchema;
          const definition = {
            name, label: tool.label, description: tool.description, parameters: tool.inputSchema,
            exposure: tool.exposure, namespace: server.namespace, annotations: tool.annotations, outputSchema,
            async execute(_id, args, signal) {
              if (definitions.get(name)?.key !== key) throw new Error('This MCP tool has changed. Search again.');
              const result = await request({ name, revision: server.revision, arguments: args }, signal);
              return resultForPi(result, server === resources ? args.server : server.name, tool.original, server === resources, nested.has(_id), sdk);
            },
          };
          definitions.set(name, { key, definition });
          pi.registerTool(definition);
        }
      }
      // The SDK has no unregisterTool; hidden also removes codemode reachability.
      for (const [name, { definition }] of definitions) if (!keep.has(name)) {
        definitions.delete(name);
        pi.registerTool({ ...definition, exposure: 'hidden' });
      }
      for (const [revision, wait] of connecting) {
        if (rows.some(row => row.revision === revision && row.connecting)) continue;
        connecting.delete(revision);
        wait.resolve();
      }
      const active = pi.getActiveTools();
      const groups = resources ? [...rows, resources] : rows;
      // The first prompt can arrive before tools/list. Activate discovery from the
      // advertised route while Pi waits for calls to the pending namespace.
      const search = groups.some(row => row.prompt?.includes('(tool_search)') || row.tools?.some(tool => tool.exposure === 'deferred'));
      const codemode = groups.some(row => row.prompt?.includes('(codemode)') || row.tools?.some(tool => tool.exposure === 'codemode'));
      const next = [...active];
      if (search && !active.includes('tool_search')) next.push('tool_search');
      if (codemode && !active.includes('codemode') &&
          pi.getSettings().codemode?.enabled !== false && pi.getAllTools().some(tool => tool.name === 'codemode')) {
        next.push('codemode');
      }
      if (next.length !== active.length) pi.setActiveTools(next);
    }
    function shutdown() {
      generation++;
      channel?.close(); channel = undefined;
      for (const settle of pending.values()) settle({ error: fail });
      pending.clear(); nested.clear();
      update([]);
      ready?.(); ready = undefined;
      direct?.resolve(); direct = undefined;
    }
    pi.on('session_start', async (_event, ctx) => {
      if (channel) shutdown();
      const current = ++generation;
      // Only the first snapshot, which the host sends before connecting: the RPC adapter holds
      // every command until this handler returns.
      const started = new Promise(resolve => { ready = resolve; });
      direct = Promise.withResolvers();
      try {
        channel = connect(message => {
          if (current !== generation) return;
          if (message.provider) {
            Promise.resolve().then(() => ctx.modelRegistry.getApiKeyForProvider(message.provider))
              .catch(() => undefined).then(token => {
                if (generation === current) channel?.send({ credential: message.credential, token });
              });
          } else if (message.servers) {
            update(message.servers, message.resources);
            ready?.(); ready = undefined;
            if (!message.servers.some(row => row.connecting && row.direct)) { direct?.resolve(); direct = undefined; }
          } else {
            pending.get(message.id)?.(message); pending.delete(message.id);
          }
        }, () => { if (generation === current) shutdown(); }, ctx);
        registerServers(pi.getMcpServers());
      } catch { shutdown(); }
      await started;
    });
    function registerServers(servers) {
      // Only SDK-validated registrations; never serialize an extension's path or runtime state.
      channel?.send({ registrations: Object.fromEntries(servers.map(({ name, config }) => [name, config])) });
    }
    pi.on('mcp_servers_change', event => registerServers(event.servers));
    pi.on('session_shutdown', shutdown);
    pi.on('tool_call', async event => {
      if (event.parentToolCallId && definitions.has(event.toolName)) nested.add(event.toolCallId);
      if (event.toolName === 'tool_search') await Promise.allSettled([...connecting.values()].map(wait => wait.promise));
    });
    pi.on('tool_result', event => { nested.delete(event.toolCallId); });
    pi.on('before_agent_start', async event => {
      if (direct) {
        const waiting = direct;
        let timer;
        await Promise.race([waiting.promise, new Promise(resolve => { timer = setTimeout(resolve, directWait); })]);
        clearTimeout(timer);
        if (direct === waiting) direct = undefined; // Once: a hung server doesn't delay every prompt.
      }
      const sections = event.systemPromptOptions?.sections;
      const lines = [...servers.values()].flatMap(server => server.prompt ? [server.prompt] : []);
      if (sections && lines.length) {
        if (lines.some(line => line.includes('(codemode)'))) lines.unshift('Call the tools of `codemode` servers from codemode scripts.');
        sections.mcp_servers = lines.join('\n');
      }
    });
    pi.registerCommand('mcp', {
      description: 'Show MCP servers and their tools',
      handler: async (_args, ctx) => {
        const lines = [...servers.values()].map(row => row.status);
        for (const { name, extensionPath } of pi.getMcpServers()) {
          const source = servers.get(name)?.configuredBy;
          if (source) lines.push(`overridden: "${name}" registered by ${extensionPath} is overridden by ${source}`);
        }
        ctx.ui.notify(lines.join('\n') || (channel ? 'No MCP servers configured.' : fail), 'info');
      },
    });
  };
}
