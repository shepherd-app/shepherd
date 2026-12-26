// Pi's RPC vocabulary over the public AgentSession + AgentSessionRuntime APIs.
// The caller owns process launch, the protocol stream and Shepherd-specific commands.
import { AsyncLocalStorage } from 'node:async_hooks';
import { randomUUID } from 'node:crypto';
import { recoveryWireValue } from './recovery.mjs';

function extensionUI(defaults, pending, emit, closed) {
  function request(method, fields, id = randomUUID()) {
    emit({ type: 'extension_ui_request', method, id, ...fields });
  }

  async function ask(method, fields, { timeout, signal } = {}) {
    const fallback = method === 'confirm' ? false : undefined;
    if (closed() || signal?.aborted) return fallback;
    const id = randomUUID();
    const { promise, resolve } = Promise.withResolvers();
    const cancel = () => resolve(undefined);
    const timer = timeout ? setTimeout(cancel, timeout) : undefined;
    signal?.addEventListener('abort', cancel);
    pending.set(id, resolve);
    try {
      request(method, { ...fields, timeout }, id);
      const reply = await promise;
      if (!reply || reply.cancelled) return fallback;
      return method === 'confirm' ? reply.confirmed === true : reply.value;
    } finally {
      signal?.removeEventListener('abort', cancel);
      clearTimeout(timer);
      pending.delete(id);
    }
  }

  const setEditorText = text => request('set_editor_text', { text });
  return {
    // Keep Pi's theme and its headless defaults for TUI-only methods.
    ...defaults,
    select: (title, options, opts) => ask('select', { title, options }, opts),
    confirm: (title, message, opts) => ask('confirm', { title, message }, opts),
    input: (title, placeholder, opts) => ask('input', { title, placeholder }, opts),
    editor: (title, prefill) => ask('editor', { title, prefill }),
    notify: (message, notifyType) => request('notify', { message, notifyType }),
    setTitle: title => request('setTitle', { title }),
    setStatus: (statusKey, statusText) => request('setStatus', { statusKey, statusText }),
    setWidget(widgetKey, widgetLines, options) {
      if (typeof widgetLines !== 'function') {
        request('setWidget', { widgetKey, widgetLines, widgetPlacement: options?.placement });
      }
    },
    setEditorText,
    pasteToEditor: setEditorText,
    setTheme: () => ({ success: false, error: 'Theme switching not supported in RPC mode' }),
  };
}

// Streaming snapshots grow throughout a turn. The wire carries just the delta,
// current usage and tool identity, followed by the authoritative message_end.
function wireEvent(event) {
  if (event.type !== 'message_update') return event;
  const { partial, ...delta } = event.assistantMessageEvent;
  if (delta.type === 'toolcall_start') {
    const call = partial.content[delta.contentIndex];
    delta.id = call.id;
    delta.toolName = call.name;
  }
  return { type: event.type, usage: event.message.usage, assistantMessageEvent: delta };
}

function slashCommands(session) {
  const commands = [];
  function add(source, name, { description, sourceInfo }) {
    commands.push({ source, name, description, sourceInfo });
  }
  for (const item of session.extensionRunner.getRegisteredCommands()) add('extension', item.invocationName, item);
  for (const item of session.promptTemplates) add('prompt', item.name, item);
  for (const item of session.resourceLoader.getSkills().skills) add('skill', `skill:${item.name}`, item);
  return { commands };
}

async function bash({ command, id, excludeFromContext }, { session }) {
  const hook = await session.extensionRunner.emitUserBash({
    type: 'user_bash', cwd: session.sessionManager.getCwd(), command, excludeFromContext: excludeFromContext ?? false,
  });
  if (!hook?.result) return session.executeBash(command, undefined, { id, excludeFromContext, operations: hook?.operations });
  session.recordBashResult(command, hook.result, { excludeFromContext });
  return hook.result;
}

function entries({ since }, { session: { sessionManager } }) {
  let entries = sessionManager.getEntries();
  if (since !== undefined) {
    const cursor = entries.findIndex(entry => entry.id === since);
    if (cursor < 0) throw new Error(`Entry not found: ${since}`);
    entries = entries.slice(cursor + 1);
  }
  return { entries: sessionManager.getHydratedEntries?.(entries) ?? entries, leafId: sessionManager.getLeafId() };
}

function sessionState(session) {
  const { model, thinkingLevel, isStreaming, isCompacting, steeringMode, followUpMode, sessionFile,
    sessionId, sessionName, autoCompactionEnabled, pendingMessageCount } = session;
  return { model, thinkingLevel, isStreaming, isCompacting, steeringMode, followUpMode, sessionFile,
    sessionId, sessionName, autoCompactionEnabled, pendingMessageCount, messageCount: session.messages.length };
}

const piCommands = {
  prompt: ({ message, images, streamingBehavior, workerReport }, { session, accept }) => session.prompt(message, {
    // Distinct from extension input: still run UserPromptSubmit hooks.
    images, streamingBehavior, source: workerReport === true ? 'shepherd-worker' : 'rpc', preflightResult: disposition => accept({ disposition }),
  }),
  steer: async ({ message, images }, { session }) => ({ disposition: await session.steer(message, images, { source: 'rpc' }) }),
  follow_up: async ({ message, images }, { session }) => ({ disposition: await session.followUp(message, images, { source: 'rpc' }) }),
  abort: (_, { session }) => session.abort(),
  clear_queue: (_, { session }) => session.clearQueue(),
  get_commands: (_, { session }) => slashCommands(session),
  get_session_stats: (_, { session }) => session.getSessionStats(),
  get_available_models: (_, { session }) => ({ models: session.modelRuntime.getAvailableSnapshot() }),
  async set_model({ provider, modelId }, { session }) {
    const model = session.modelRuntime.getAvailableSnapshot().find(item => item.provider === provider && item.id === modelId);
    if (!model) throw new Error(`Model not found: ${provider}/${modelId}`);
    await session.setModel(model);
    return model;
  },
  cycle_model: async (_, { session }) => (await session.cycleModel()) ?? null,
  get_available_thinking_levels: (_, { session }) => ({ levels: session.getAvailableThinkingLevels() }),
  set_thinking_level: ({ level }, { session }) => session.setThinkingLevel(level),
  cycle_thinking_level(_, { session }) {
    const level = session.cycleThinkingLevel();
    return level === undefined ? null : { level };
  },
  set_steering_mode: ({ mode }, { session }) => session.setSteeringMode(mode),
  set_follow_up_mode: ({ mode }, { session }) => session.setFollowUpMode(mode),
  compact: ({ customInstructions }, { session }) => session.compact(customInstructions),
  set_auto_compaction: ({ enabled }, { session }) => session.setAutoCompactionEnabled(enabled),
  set_auto_retry: ({ enabled }, { session }) => session.setAutoRetryEnabled(enabled),
  abort_retry: (_, { session }) => session.abortRetry(),
  bash,
  abort_bash: (_, { session }) => session.abortBash(),
  export_html: async ({ outputPath }, { session }) => ({ path: await session.exportToHtml(outputPath) }),
  get_entries: entries,
  get_messages: (_, { session }) => ({ messages: session.messages }),
  get_last_assistant_text: (_, { session }) => ({ text: session.getLastAssistantText() ?? null }),
  get_tree: (_, { session: { sessionManager } }) => ({ tree: sessionManager.getTree(), leafId: sessionManager.getLeafId() }),
  get_fork_messages: (_, { session }) => ({ messages: session.getUserMessagesForForking() }),
  async fork({ entryId }, { runtime }) {
    const { cancelled, selectedText } = await runtime.fork(entryId);
    return { cancelled, text: selectedText };
  },
  async clone(_, { runtime, session }) {
    const leaf = session.sessionManager.getLeafId();
    if (!leaf) throw new Error('Cannot clone session: no current entry selected');
    const { cancelled } = await runtime.fork(leaf, { position: 'at' });
    return { cancelled };
  },
  new_session: ({ parentSession }, { runtime }) => runtime.newSession({ parentSession }),
  switch_session: ({ sessionPath }, { runtime }) => runtime.switchSession(sessionPath),
  set_session_name({ name }, { session }) {
    if (!name.trim()) throw new Error('Session name cannot be empty');
    session.setSessionName(name.trim());
  },
};

/**
 * Serve until EOF, shutdown or signal. Resolves to the process exit code.
 * commands[type](command, context) returns response data or throws a wire error.
 * beforeCommand(type, context) runs synchronously and may throw to reject.
 * state(context) augments get_state. onBound(context) may return a teardown.
 * context.accept(data) acknowledges a long-running command before it settles.
 */
export async function runRpc({ runtime, session = runtime.session, commands = {}, state = () => ({}), onBound, beforeCommand,
  input = process.stdin, output = process.stdout, signal }) {
  const handlers = {
    ...piCommands,
    get_state: async (_, ctx) => ({ ...sessionState(ctx.session), ...await state(ctx) }),
    ...commands,
  };
  const pending = new Map();
  const done = Promise.withResolvers();
  let stopping = false, ready = false, requested = false;
  const promptScope = new AsyncLocalStorage();
  const prompts = new Set();
  let active = 0, dirty = false;
  let drain, cleanup;

  function emit(record) {
    if (output.destroyed) return;
    if (!output.write(JSON.stringify(record, recoveryWireValue) + '\n') && !drain && !stopping) {
      drain = Promise.withResolvers();
      output.once('drain', drained);
    }
  }
  function drained() {
    drain?.resolve();
    drain = undefined;
  }
  function stop(code = 0) {
    if (stopping) return;
    stopping = true;
    drained();
    for (const cancel of pending.values()) cancel();
    done.resolve(code);
  }
  function checkIdle() {
    if (requested && ready && !active && session.isIdle) stop();
  }
  function context(accept) {
    return {
      session, runtime, emit, accept,
      get prompting() { return prompts.size > 0; },
      get pendingUI() { return pending.size > 0; },
      invalidateSkills() {
        dirty = true;
        emit({ type: 'skills_changed' });
      },
    };
  }

  async function bind(next) {
    cleanup?.();
    session = next;
    let aborted = false;
    const promptStopped = () => {
      const owner = promptScope.getStore();
      return prompts.has(owner) && owner.stopped;
    };
    const unsubscribe = next.subscribe(event => {
      if (event.type === 'agent_start') {
        // Stop can arrive during input/auth, before AgentSession has a run
        // to abort. Cancel only that prompt, not the next submitted turn.
        aborted = promptStopped();
        if (aborted) next.agent.abort();
      }
      if (event.type === 'message_end' && event.message.role === 'assistant') {
        aborted = event.message.stopReason === 'aborted';
      }
      if (event.type === 'agent_settled') {
        // Direct Agent.abort() does not set AgentSession's abort flag.
        emit({ ...event, aborted: event.aborted || aborted || promptStopped() });
        aborted = false;
        checkIdle();
      } else emit(wireEvent(event));
    });
    const pressure = next.agent.subscribe(() => drain?.promise);
    let release;
    cleanup = () => {
      unsubscribe();
      pressure();
      release?.();
    };
    // These extension actions change sessions without a separate wire command.
    const action = (type, perform) => async (...args) => {
      beforeCommand?.(type, context());
      return perform(...args);
    };
    await next.bindExtensions({
      mode: 'rpc',
      uiContext: extensionUI(next.extensionRunner.getUIContext(), pending, emit, () => stopping),
      onError: ({ extensionPath, event, error }) => emit({ type: 'extension_error', extensionPath, event, error }),
      shutdownHandler() {
        requested = true;
        checkIdle();
      },
      commandContextActions: {
        waitForIdle: () => next.waitForIdle(),
        reload: action('reload', () => next.reload()),
        newSession: action('new_session', options => runtime.newSession(options)),
        switchSession: action('switch_session', (path, options) => runtime.switchSession(path, options)),
        fork: action('fork', async (id, options) => ({ cancelled: (await runtime.fork(id, options)).cancelled })),
        navigateTree: action('navigate_tree', async (id, options) => ({ cancelled: (await next.navigateTree(id, options)).cancelled })),
      },
    });
    if (!stopping) {
      const teardown = await onBound?.(context());
      if (stopping) teardown?.();
      else release = teardown;
    }
  }
  runtime.setRebindSession(next => {
    for (const diagnostic of runtime.takeUnreportedDiagnostics()) process.stderr.write(diagnostic.message + '\n');
    binding = Promise.resolve().then(() => bind(next));
    return binding;
  });

  async function dispatch({ type, id, ...fields }) {
    const envelope = { type: 'response', id, command: type };
    let answered = false;
    function accept(data) {
      if (answered) return;
      emit({ ...envelope, success: true, data });
      answered = true;
    }
    active++;
    try {
      let gate;
      do {
        gate = binding;
        await gate;
      } while (gate !== binding);
      if (stopping) return;
      const ctx = context(accept);
      // Do not yield between the guard and handler. A recovery handler can set
      // its busy flag before the next command from this same input chunk.
      beforeCommand?.(type, ctx);
      if (!Object.hasOwn(handlers, type)) throw new Error(`Unknown command: ${type}`);
      if (type === 'abort' && prompts.size) {
        for (const prompt of prompts) prompt.stopped = true;
        for (const cancel of pending.values()) cancel();
      }
      const prompt = type === 'prompt' ? { stopped: false } : undefined;
      if (prompt) prompts.add(prompt);
      try {
        const invoke = () => handlers[type]({ type, id, ...fields }, ctx);
        const data = await (prompt ? promptScope.run(prompt, invoke) : invoke());
        if (type === 'refresh_skills') dirty = false;
        accept(data);
      } finally {
        if (prompt && prompts.delete(prompt) && prompts.size === 0 && dirty) emit({ type: 'skills_changed' });
      }
    } catch (error) {
      // Provider failures after acceptance are reported in the session stream.
      if (!answered) emit({ ...envelope, success: false, error: error?.message ?? String(error) });
    } finally {
      active--;
      checkIdle();
    }
  }

  // Only LF frames records. Readline would split valid U+2028/U+2029 in prompts.
  let tail = '';
  function read(chunk) {
    let start = 0;
    for (let lf; (lf = chunk.indexOf('\n', start)) !== -1;) {
      const line = tail + chunk.slice(start, lf);
      start = lf + 1;
      tail = '';
      if (!line.trim()) continue;
      try {
        const command = JSON.parse(line);
        if (command.type === 'extension_ui_response') pending.get(command.id)?.(command);
        else void dispatch(command);
      } catch (error) {
        emit({ type: 'response', command: 'parse', success: false, error: `Failed to parse command: ${error.message}` });
      }
    }
    tail += chunk.slice(start);
  }
  const end = () => stop();
  const broken = () => { drained(); stop(1); };
  let signalled = false;
  function interrupt(name) {
    const code = name === 'SIGHUP' ? 129 : 143;
    if (signalled) process.exit(code);
    signalled = true;
    stop(code);
  }
  if (signal) {
    signal.addEventListener('abort', end);
    if (signal.aborted) end();
  } else {
    process.on('SIGTERM', interrupt).on('SIGHUP', interrupt);
  }
  output.on('error', broken);
  input.setEncoding('utf8');
  // Defer binding one microtask: even a synchronous session_start can now ask
  // a question. Only dialog answers bypass the startup barrier. EOF and signals
  // must reach dispose even when a startup hook needs session_shutdown to exit.
  let binding = Promise.resolve().then(() => stopping ? undefined : bind(session));
  input.on('end', end).on('error', broken).on('data', read);
  try {
    await Promise.race([binding, done.promise]);
    ready = true;
    checkIdle();
    return await done.promise;
  } finally {
    stop();
    input.off('data', read).off('end', end).off('error', broken);
    input.pause();
    runtime.setRebindSession(undefined);
    cleanup?.();
    try {
      await runtime.dispose();
      if (!signalled && !output.destroyed) await new Promise(resolve => output.write('', resolve));
    } finally {
      output.off('error', broken).off('drain', drained);
      signal?.removeEventListener('abort', end);
      process.off('SIGTERM', interrupt).off('SIGHUP', interrupt);
    }
  }
}
