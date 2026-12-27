import { realpathSync } from 'node:fs';
import { createRequire } from 'node:module';
import { spawn } from 'node:child_process';
import { isAbsolute, join, resolve } from 'node:path';
import { text } from 'node:stream/consumers';
import { pathToFileURL } from 'node:url';
import { createModelRuntime, packageRoot } from './provider.mjs';
import { createResources, watchSkillPaths } from './resources.mjs';
import { historyCommand, historyExtension, historyManager, historySettings } from './history.mjs';
import { createRecovery, recoveryExtension } from './recovery.mjs';
import { mcpExtension } from './mcp.mjs';
import { runRpc } from './rpc.mjs';

export { packageRoot };

function openSession({ SessionManager }, args, cwd) {
  const options = { id: args.sessionId };
  if (args.noSession) return SessionManager.inMemory(cwd, options);
  const dir = args.sessionDir && resolve(args.sessionDir);
  if (args.session) return SessionManager.open(resolve(args.session), dir, cwd);
  if (args.sessionId) {
    const existing = SessionManager.findById(cwd, args.sessionId, dir);
    if (existing) return SessionManager.open(existing, dir, cwd);
  }
  if (args.continue) return SessionManager.continueRecent(cwd, dir);
  return SessionManager.create(cwd, dir, options);
}

async function servicesFor(sdk, ai, args, context, manager, activeSession) {
  const { agentDir, cwd } = context;
  const modelRuntime = await createModelRuntime(sdk, { agentDir, compat: ai });
  const requested = args.extensions ?? [];
  const { builtInExtensions } = await import(pathToFileURL(join(process.env.PI_PACKAGE_DIR, 'dist/extensions/index.js')).href);
  const mcpSDK = await import(pathToFileURL(join(process.env.PI_PACKAGE_DIR, 'node_modules/@earendil-works/pi-mcp/dist/index.js')).href);
  const factories = builtInExtensions.map(input => input.name === 'mcp' ? { ...input, factory: mcpExtension({ sdk: mcpSDK }) } : input);
  // These helpers aren't exported by Pi's extension API. Share the SDK's own
  // functions after extension registration, never the prompt or its arguments.
  const { loadPromptTemplates, expandPromptTemplate } = await import(pathToFileURL(join(process.env.PI_PACKAGE_DIR, 'dist/core/prompt-templates.js')).href);
  factories.push(recoveryExtension, historyExtension(sdk, ai, activeSession), pi => {
    pi.events.emit('shepherd:prompt-template-api', Object.freeze({ loadPromptTemplates, expandPromptTemplate }));
  });
  const { settingsManager, resourceLoader } = createResources(sdk, {
    cwd, agentDir, projectTrusted: args.projectTrustOverride ?? new sdk.ProjectTrustStore(agentDir).get(cwd) ?? false,
    additionalExtensionPaths: requested,
    disabledBuiltinExtensions: args.noMcp || !process.env.SHEPHERD_MCP_EXECUTABLE ? ['mcp'] : [], extensionFactories: factories,
    additionalSkillPaths: args.skills, additionalPromptTemplatePaths: args.promptTemplates,
    additionalThemePaths: args.themes, noExtensions: args.noExtensions, noSkills: args.noSkills,
    noThemes: args.noThemes, noPromptTemplates: args.noPromptTemplates, noContextFiles: args.noContextFiles,
    systemPrompt: args.systemPrompt, appendSystemPrompt: args.appendSystemPrompt,
  });
  await resourceLoader.reload();
  const { runtime, errors } = resourceLoader.getExtensions();
  if (errors.length) throw new Error(errors.map(({ path, error }) => `Failed to load extension "${path}": ${error}`).join('\n'));
  for (const { name, config } of runtime.pendingProviderRegistrations.splice(0)) modelRuntime.registerProvider(name, config);
  for (const { provider } of runtime.pendingNativeProviderRegistrations.splice(0)) modelRuntime.registerNativeProvider(provider);
  for (const { definition } of runtime.pendingVirtualModelRegistrations.splice(0)) modelRuntime.registerVirtualModel(definition);
  for (const [key, value] of args.unknownFlags) runtime.flagValues.set(key, value);
  const settings = historySettings(sdk, () => manager, settingsManager);
  return { agentDir, cwd, modelRuntime, settingsManager: settings, resourceLoader, diagnostics: [] };
}

// Resolve after extension providers register, on startup and every session replacement.
export async function createSession(sdk, ai, args, services, sessionManager, sessionStartEvent) {
  const { modelRuntime, settingsManager } = services;
  const patterns = args.models ?? settingsManager.getEnabledModels();
  const scope = patterns?.length ? await sdk.resolveModelScopeWithDiagnostics(patterns, modelRuntime,
    { signal: AbortSignal.timeout(15_000) }) : { scopedModels: [], diagnostics: [] };
  const { scopedModels } = scope;
  const diagnostics = [...services.diagnostics, ...scope.diagnostics];
  if (args.provider && !args.model) throw new Error(`--provider requires --model (for example: --provider ${args.provider} --model <pattern>)`);
  const resolved = args.model ? sdk.resolveCliModel({ cliProvider: args.provider, cliModel: args.model,
    cliThinking: args.thinking, inlineApiKey: Boolean(args.apiKey), modelRuntime }) : {};
  if (resolved.error) throw new Error(resolved.error);
  if (resolved.warning) diagnostics.push({ type: 'warning', message: resolved.warning });

  // A scope limits cycling, not restoration of a previously selected model.
  let selection = resolved;
  if (!resolved.model && scopedModels.length && !sessionManager.buildSessionContext().messages.length) {
    const provider = settingsManager.getDefaultProvider();
    const id = settingsManager.getDefaultModel();
    const saved = provider && id && modelRuntime.getModel(provider, id);
    selection = (saved && scopedModels.find(entry => ai.modelsAreEqual(entry.model, saved))) || scopedModels[0];
  }
  if (args.apiKey) {
    if (!selection.model) throw new Error('--api-key requires a model to be specified via --model, --provider/--model, or --models');
    await modelRuntime.setRuntimeApiKey(selection.model.provider, args.apiKey);
  }
  const result = await sdk.createAgentSessionFromServices({ services, sessionManager, sessionStartEvent,
    model: selection.model, thinkingLevel: args.thinking ?? selection.thinkingLevel, scopedModels,
    tools: args.tools, excludeTools: args.excludeTools, noTools: args.noTools ? 'all' : args.noBuiltinTools ? 'builtin' : undefined });
  if (result.session.model) {
    if (args.thinking !== undefined || resolved.thinkingLevel) result.session.setThinkingLevel(result.session.thinkingLevel);
    if (result.modelFallbackMessage) diagnostics.push({ type: 'warning', message: result.modelFallbackMessage });
  }
  return { ...result, services, diagnostics };
}

async function makeRuntime(sdk, ai, args, agentDir) {
  const cwd = process.cwd();
  return sdk.createAgentSessionRuntime(async context => {
    const manager = historyManager(sdk, context.sessionManager);
    let session;
    const services = await servicesFor(sdk, ai, args, context, manager, () => session);
    const result = await createSession(sdk, ai, args, services, manager.forSession(), context.sessionStartEvent);
    session = result.session;
    return result;
  }, { cwd, agentDir, sessionManager: openSession(sdk, args, cwd) });
}

function serve(sdk, runtime, ai, ignore) {
  let recovery;
  const history = (command, ctx) => historyCommand(sdk, ctx.session, command);
  return runRpc({ runtime,
    onBound(ctx) {
      recovery = createRecovery({ sdk, session: ctx.session, emit: ctx.emit, isBusy: () => ctx.pendingUI || ctx.prompting,
        isRetryableAssistantError: ai.isRetryableAssistantError });
      const close = watchSkillPaths(ctx.session.resourceLoader.getSkillWatchPaths(), ctx.invalidateSkills,
        error => console.error(`Skills: ${error.message}`), ignore);
      return () => { close(); recovery.dispose(); };
    },
    beforeCommand(type) {
      if (recovery?.busy && !type.startsWith('get_') && !['abort','recover_checkpoint','resume_session'].includes(type)) throw new Error('recovery_busy');
      if (['set_model','set_thinking_level','cycle_model','cycle_thinking_level','navigate_tree','reload','refresh_skills'].includes(type)) recovery?.invalidate();
    },
    state: ({ session }) => ({ checkpointRecovery: recovery.getRecoveryState(), isStreaming: recovery.busy || session.isStreaming }),
    commands: {
      get_messages: history, get_entries: history, get_image: history,
      get_restart_recovery: () => recovery.getRestartRecovery(),
      get_recovery_operation: ({ operationID }) => ({ receipt: recovery.getRecoveryOperation(operationID) ?? null }),
      resume_session: ({ token, operationID }) => recovery.resumeSession(token, operationID),
      recover_checkpoint: ({ token, operationID }) => recovery.recoverCheckpoint(token, operationID),
      abort: () => recovery.abort(),
      refresh_skills: (_, ctx) => {
        if (ctx.prompting || !ctx.session.isIdle) throw new Error('skills_busy');
        return ctx.session.resourceLoader.refreshSkills(ctx.session);
      },
    },
  });
}

async function printInput(root, parsed) {
  const stdinContent = process.stdin.isTTY ? undefined : (await text(process.stdin)).trim() || undefined;
  const { buildInitialMessage } = await import(pathToFileURL(join(root, 'dist/cli/initial-message.js')).href);
  let files;
  if (parsed.fileArgs.length) {
    const { processFileArguments } = await import(pathToFileURL(join(root, 'dist/cli/file-processor.js')).href);
    // AgentSession resizes images after extension hooks select the request model.
    files = await processFileArguments(parsed.fileArgs, { autoResizeImages: false });
  }
  // Pi consumes only the first positional message; the rest are separate prompts.
  return buildInitialMessage({ parsed, stdinContent, fileText: files?.text, fileImages: files?.images });
}

export async function runCLI(argv, { sdkEntry = 'dist/index.js' } = {}) {
  const { PI_PACKAGE_DIR: root, PI_CODING_AGENT_DIR: agentDir } = process.env;
  if (!root || !agentDir || !isAbsolute(root) || !isAbsolute(agentDir)) throw new Error('Missing Shepherd Pi paths');
  if (argv[0] === 'mcp') {
    const executable = process.env.SHEPHERD_MCP_EXECUTABLE;
    if (!executable || !isAbsolute(executable)) throw new Error('Missing Shepherd MCP service.');
    if (!['list', 'login', 'logout'].includes(argv[1])) return 2;
    return new Promise((resolve, reject) => {
      const child = spawn(executable, ['--thread-mcp', ...argv.slice(1)], { stdio: 'inherit' });
      child.once('error', reject);
      child.once('exit', code => resolve(code ?? 1));
    });
  }
  const stock = realpathSync(join(root, 'package.json'));
  const require = createRequire(stock);
  process.env.PI_PACKAGE_DIR = packageRoot(root);
  await import(pathToFileURL(join(root, 'dist/config.js')).href);
  // Project namespace is fixed during import. Document paths in the system prompt
  // must still name the stable SDK, otherwise a restart invalidates recovery.
  // The publisher's bundled entry has its own inlined config module. It must
  // capture the same project namespace before switching back to stock assets.
  if (sdkEntry === 'dist/index.js') process.env.PI_PACKAGE_DIR = root;
  const sdk = await import(pathToFileURL(join(root, sdkEntry)).href);
  process.env.PI_PACKAGE_DIR = root;
  // The SDK entry point skips Pi's CLI network bootstrap. Never consult project proxy settings.
  const http = await import(pathToFileURL(join(root, 'dist/core/http-dispatcher.js')).href);
  const bootstrap = sdk.SettingsManager.create(process.cwd(), agentDir, { projectTrusted: false });
  http.applyHttpProxySettings(bootstrap.getGlobalSettings().httpProxy);
  http.configureHttpDispatcher(bootstrap.getHttpIdleTimeoutMs());
  const args = sdk.parseArgs(argv[0] === 'update' ? [] : argv);
  const error = args.diagnostics.find(item => item.type === 'error');
  if (error) throw new Error(error.message);
  if (args.version) { console.log(sdk.VERSION); return 0; }
  const ai = await import(pathToFileURL(join(root, 'node_modules/@earendil-works/pi-ai/dist/compat.js')).href);
  if (argv.length === 2 && argv[0] === 'update' && argv[1] === '--models') {
    const signal = AbortSignal.timeout(15_000);
    const models = await createModelRuntime(sdk, { agentDir, compat: ai, allowModelNetwork: false, signal });
    const result = await models.refresh({ allowNetwork: true, force: true, signal });
    if (result.aborted) throw new Error('Model catalog refresh timed out.');
    for (const [provider, failure] of result.errors) {
      if (failure.code !== 'oauth') throw new Error('Could not refresh model catalogs.');
      console.error('Sign in again to refresh models for ' + provider);
    }
    console.log('Model catalogs refreshed');
    return 0;
  }
  if (args.mode === 'rpc' && args.fileArgs.length) throw new Error('@file arguments are not supported in RPC mode');
  const input = args.mode === 'rpc' ? undefined : await printInput(root, args);
  const runtime = await makeRuntime(sdk, ai, args, agentDir);
  for (const diagnostic of runtime.takeUnreportedDiagnostics()) console.error(diagnostic.message);
  if (!runtime.session.model && runtime.modelFallbackMessage) {
    console.error(runtime.modelFallbackMessage);
    await runtime.dispose();
    return 1;
  }
  if (args.mode === 'rpc') return serve(sdk, runtime, ai, require('ignore'));
  return sdk.runPrintMode(runtime, { mode: args.mode ?? 'text', ...input, messages: args.messages });
}
