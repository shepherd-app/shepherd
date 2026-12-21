import { existsSync, mkdtempSync, readFileSync, realpathSync, rmSync, symlinkSync, writeFileSync } from 'node:fs';
import { createRequire } from 'node:module';
import { spawn } from 'node:child_process';
import { tmpdir } from 'node:os';
import { isAbsolute, join, resolve } from 'node:path';
import { pathToFileURL } from 'node:url';
import { createModelRuntime } from './provider.mjs';
import { createResources, refreshSkills, watchSkillPaths } from './resources.mjs';
import { historyCommand, historyExtension, historyManager, historySettings } from './history.mjs';
import { createRecovery, recoveryExtension } from './recovery.mjs';
import { mcpExtension } from './mcp.mjs';
import { runRpc } from './rpc.mjs';

// Pi's documented package-root override selects branding and the project
// namespace before its first import. Never write to the publisher's package.
export function packageRoot(root) {
  const { version, name } = JSON.parse(readFileSync(join(root, 'package.json'), 'utf8'));
  if (name !== '@earendil-works/pi-coding-agent' || !version) throw new Error('Invalid Pi package');
  const facade = mkdtempSync(join(tmpdir(), 'shepherd-pi-'));
  process.once('exit', () => rmSync(facade, { recursive: true, force: true }));
  writeFileSync(join(facade, 'package.json'), JSON.stringify({ name, version, piConfig: { configDir: '.shepherd' } }));
  for (const file of ['dist', 'node_modules', 'docs', 'examples', 'README.md', 'CHANGELOG.md']) {
    if (existsSync(join(root, file))) symlinkSync(join(root, file), join(facade, file));
  }
  return facade;
}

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
  const factories = builtInExtensions.map(input => input.name === 'mcp' ? { ...input, factory: mcpExtension() } : input);
  factories.push(recoveryExtension, historyExtension(sdk, ai, activeSession));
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

async function makeRuntime(sdk, ai, args, agentDir) {
  const cwd = process.cwd();
  return sdk.createAgentSessionRuntime(async context => {
    const manager = historyManager(sdk, context.sessionManager);
    let session;
    const services = await servicesFor(sdk, ai, args, context, manager, () => session);
    const resolved = args.model ? sdk.resolveCliModel({ cliProvider: args.provider, cliModel: args.model,
      cliThinking: args.thinking, inlineApiKey: Boolean(args.apiKey), modelRuntime: services.modelRuntime }) : {};
    if (resolved.error) throw new Error(resolved.error);
    if (args.apiKey && resolved.model) await services.modelRuntime.setRuntimeApiKey(resolved.model.provider, args.apiKey);
    const result = await sdk.createAgentSessionFromServices({ services, sessionManager: manager.forSession(),
      sessionStartEvent: context.sessionStartEvent, model: resolved.model, thinkingLevel: args.thinking ?? resolved.thinkingLevel,
      tools: args.tools, excludeTools: args.excludeTools, noTools: args.noTools ? 'all' : args.noBuiltinTools ? 'builtin' : undefined });
    session = result.session;
    return { ...result, services, diagnostics: services.diagnostics };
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
        return refreshSkills(ctx.session);
      },
    },
  });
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
  process.env.PI_PACKAGE_DIR = root;
  const sdk = await import(pathToFileURL(join(root, sdkEntry)).href);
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
  const runtime = await makeRuntime(sdk, ai, args, agentDir);
  if (args.mode === 'rpc') return serve(sdk, runtime, ai, require('ignore'));
  const [initialMessage, ...messages] = args.messages;
  return sdk.runPrintMode(runtime, { mode: args.mode ?? 'text', initialMessage, messages });
}
