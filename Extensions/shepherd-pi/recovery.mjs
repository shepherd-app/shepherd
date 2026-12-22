// Pi's part of the host's recovery protocol. The host decides whether a turn is
// authorized to resume; opening a session and inspecting a grant never run it.
import { createHash, randomUUID } from "node:crypto";
import { openSync, fsyncSync, closeSync } from "node:fs";
import { dirname } from "node:path";
import { setTimeout as delay } from "node:timers/promises";

const receiptType = "shepherd.checkpoint-recovery.v1";
const checkpointType = "shepherd.failed-checkpoint.v1";
const digest = (value, replacer) => createHash("sha256").update(JSON.stringify(value, replacer)).digest("hex");
const failed = message => message?.role === "assistant" && ["error", "aborted"].includes(message.stopReason);
const isHook = message => message.role === "custom" && message.customType === "shepherd.hook";
const refuse = reason => { throw Error(`recovery_${reason}`); };
const operationKey = id => typeof id === "string" && /^[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}$/i.test(id) ? id.toLowerCase() : undefined;

// The stock Pi provider classifier recognizes 'upstream request failed'. Use
// message_end so the normal session owns retry budget, cancellation and history.
const emptyMessage = "The provider returned no answer or tool call. Retry to continue the interrupted turn.";
const emptyError = `Upstream request failed: ${emptyMessage}`;

// Keep the internal provider classification out of the shared host protocol.
export function recoveryWireValue(key, value) {
  return (key === "errorMessage" || key === "finalError") && value === emptyError ? emptyMessage : value;
}

export function normalizeEmptyCompletion(message) {
  if (message.role !== "assistant" || !["stop", "length"].includes(message.stopReason)) return;
  if (message.content.some(p => p.type === "text" ? p.text.trim() : p.type !== "thinking")) return;
  message.stopReason = "error";
  message.errorMessage = emptyMessage;
}

// Install as a built-in factory, including when discovery of user extensions is off.
// Pi passes the same options to all handlers, including a later forced override.
const runOptions = new WeakMap();
export function recoveryExtension(pi) {
  pi.on("before_agent_start", (event, ctx) => {
    runOptions.set(ctx.sessionManager, event.systemPromptOptions);
  });
  pi.on("message_end", ({ message }) => {
    if (message.role !== "assistant") return;
    const replacement = { ...message };
    normalizeEmptyCompletion(replacement);
    // The legacy status extension may already have normalized this completion.
    if (replacement.stopReason === "error" && replacement.errorMessage === emptyMessage) {
      return { message: { ...replacement, errorMessage: emptyError } };
    }
  });
}

function appendDurably(manager, type, data) {
  manager.appendCustomEntry(type, data);
  const file = manager.getSessionFile();
  if (!file) return; // in-memory SDK session
  for (const path of [file, dirname(file)]) {
    const fd = openSync(path, "r");
    try { fsyncSync(fd); } finally { closeSync(fd); }
  }
}

// Inspect raw evidence, not just provider context: compaction and context edits
// can hide a pending effect. A new user message does not settle a missing result.
function checkEffects(messages, restart) {
  const start = messages.findLastIndex(m => m.role === "assistant" && m.stopReason === "stop") + 1;
  const decision = restart ? messages.findLastIndex(m => m.role === "assistant" && m.stopReason === "toolUse") : -1;
  const open = new Map();
  for (let i = start; i < messages.length; ++i) {
    const message = messages[i];
    if (message.role === "assistant") {
      for (const part of message.content) {
        if (part.type !== "toolCall") continue;
        if (!part.id || !part.name || open.has(part.id) || failed(message)) refuse("uncertain_tool");
        open.set(part.id, part.name);
      }
    } else if (message.role === "toolResult") {
      const nested = message.nestedCalls;
      if (!open.has(message.toolCallId) || open.get(message.toolCallId) !== message.toolName ||
          (message.isError && i > decision) || (nested && (!nested.complete || !nested.calls?.every(c => c.status === "ok")))) {
        refuse("uncertain_tool");
      }
      open.delete(message.toolCallId);
    }
  }
  if (open.size) refuse("uncertain_tool");
}

// Two closures can have identical text and different authority. The restart
// fence is declarative across processes; the actual grant also seals functions.
const functionIDs = new WeakMap();
function callableIdentity(_key, value) {
  if (typeof value !== "function") return value;
  if (!functionIDs.has(value)) functionIDs.set(value, randomUUID());
  return { recoveryFunction: functionIDs.get(value) };
}

export function createRecovery({ sdk, session, cwd, emit = () => {}, isBusy = () => false,
  isRetryableAssistantError = message => message.errorMessage === emptyError }) {
  const manager = session.sessionManager;
  const agent = session.agent;
  const sessionID = session.sessionId;
  cwd ??= manager.getCwd();
  let generation = randomUUID();
  let active, lastResponse, unavailable;
  const unconfirmed = new Set();
  const current = () => generation !== null && sessionID === session.sessionId;
  const branch = () => manager.getHydratedBranch?.() ?? manager.getBranch();
  const transcript = entries => entries.flatMap(sdk.sessionEntryToContextMessages);
  const report = (event, error) => emit({ type: "extension_error", extensionPath: "checkpoint-recovery", event, error });
  const entries = () => manager.getEntries().filter(e => e.type === "custom" && e.customType === receiptType &&
    e.data?.sessionID === sessionID && operationKey(e.data.operationID) &&
    (typeof e.data.failedEntryID === "string" || (e.data.state === "refused" && typeof e.data.error === "string")));
  const tools = () => ({ registered: session.getAllTools().map(t => session.getToolDefinition(t.name)), active: agent.state.tools });
  const authority = () => ({ cwd, model: session.model, thinking: session.thinkingLevel,
    systemPrompt: session.systemPrompt, tools: digest(tools(), callableIdentity) });
  const projectedTail = restart => manager.buildSessionProjection().entries.findLast(e =>
    e.messages.some(m => !restart || !isHook(m)));

  function getRecoveryOperation(id) {
    const operationID = operationKey(id);
    if (!operationID || !current()) return undefined;
    const receipt = entries().findLast(e => e.data.operationID === operationID)?.data;
    if (!receipt) return undefined;
    if (unconfirmed.has(operationID) || (receipt.state === "accepted" && active?.operationID !== operationID)) {
      return { ...receipt, state: "unknown" };
    }
    return { ...receipt };
  }

  // The exact structured prompt (including before_agent_start guidelines) is
  // already persisted by Pi as system entries. Replay that projection, not a
  // second before_agent_start. A forced, non-persisted prompt cannot be replayed.
  function seal() {
    if (!current() || !failed(lastResponse)) return;
    try {
      const tail = projectedTail(false);
      const source = tail?.sourceEntry;
      if (source?.type !== "message" || source.message !== lastResponse) return;
      const options = runOptions.get(manager);
      const context = digest(authority());
      unavailable = source.id;
      appendDurably(manager, checkpointType, { sessionID, failedEntryID: source.id, context, baseContext: context,
        forcedPrompt: !active && (!options || options.forceSystemPrompt !== undefined),
        transcript: digest(transcript(branch())) });
      unavailable = undefined;
    } catch {
      report("checkpoint", "The failed turn has no durable recovery checkpoint. Nothing will be resent.");
    }
  }

  const unsubscribe = session.subscribe(event => {
    if (event.type === "agent_start") lastResponse = undefined;
    if (event.type === "message_end" && event.message.role === "assistant") lastResponse = event.message;
    if (event.type === "agent_settled") {
      seal();
      runOptions.delete(manager);
      lastResponse = undefined;
    }
  });

  function checkpoint(restart) {
    if (!current()) refuse("stale");
    if (active || isBusy() || !session.isIdle || session.isBashRunning || session.hasPendingBashMessages ||
        session.pendingMessageCount || agent.hasQueuedMessages()) refuse("busy");
    const tail = projectedTail(restart);
    const source = tail?.sourceEntry;
    if (!restart && (source?.type !== "message" || !failed(source.message) || tail.messages.at(-1) !== source.message)) {
      refuse("not_failed");
    }
    const history = entries();
    if (!restart && history.some(e => e.data.failedEntryID === source.id && e.data.state !== "refused")) refuse("consumed");
    const raw = branch();
    const start = restart ? raw.findLastIndex(e => e.type === "message" && e.message.role === "user") + 1 : 0;
    const relevant = restart ? raw.slice(start).filter(e => e.customType === receiptType && e.data?.sessionID === sessionID) : history;
    const latest = new Map(relevant.map(e => [e.data.operationID, e.data.state]));
    for (const [id, state] of latest) {
      if (state === "accepted" || state === "unknown" || unconfirmed.has(id)) refuse("unknown");
    }
    const messages = transcript(raw);
    const leafID = manager.getLeafId();
    if (restart) {
      const last = messages.findLast(m => m.role !== "system" && !isHook(m));
      if (!last || (last.role === "assistant" && last.stopReason === "stop")) refuse("completed");
      if (!["assistant", "user", "toolResult"].includes(last.role)) refuse("uncertain_context");
      if (last.role === "assistant" && !failed(last)) refuse("uncertain_tool");
      checkEffects(messages, true);
      const definitions = tools();
      const fence = digest({ sessionID, leafID, branch: raw, cwd, model: session.model,
        thinking: session.thinkingLevel, systemPrompt: session.systemPrompt, tools: definitions });
      return { token: digest({ fence, tools: digest(definitions, callableIdentity) }), fence, leafID };
    }
    const index = raw.findLastIndex(e => e.type === "custom" && e.customType === checkpointType && e.data?.failedEntryID === source.id);
    const stored = raw[index]?.data;
    if (unavailable === source.id || stored?.sessionID !== sessionID) refuse("checkpoint_unavailable");
    const configuration = authority();
    if (stored.forcedPrompt || (stored.baseContext ?? stored.context) !== digest(configuration) ||
        (stored.transcript && stored.transcript !== digest(transcript(raw.slice(0, index))))) refuse("context_changed");
    checkEffects(messages, false);
    const failedEntryID = source.id;
    return { token: digest({ sessionID, generation, leafID, failedEntryID, ...configuration }), failedEntryID };
  }

  function state(restart) {
    try { return { version: 1, checkpoint: checkpoint(restart) }; }
    catch (error) { return { version: 1, refusal: error.message }; }
  }

  function omitFailure(restart) {
    const tail = projectedTail(restart);
    const source = tail?.sourceEntry;
    if (source?.type === "message" && failed(source.message)) {
      const edit = manager.appendContextEdit(source.id, null);
      emit({ type: "entry_appended", entry: manager.getEntry(edit) });
    }
    session.refreshContext();
  }

  // AgentSession owns turn_end. The host of a direct Agent continuation owns
  // agent_before_settle, where e.g. a waiting child's result can become ready.
  // Let Pi validate proposed drafts on a disposable in-memory branch first.
  function appendDraft(target, draft) {
    switch (draft.type) {
      case "custom": return target.appendCustomEntry(draft.customType, draft.data);
      case "custom_message": return target.appendCustomMessageEntry(draft.customType, draft.content, draft.display, draft.details);
      case "context_edit": return target.appendContextEdit(draft.targetId, draft.replacement);
      case "compaction": return target.appendCompaction(draft.summary, draft.firstKeptEntryId,
        session.getContextUsage()?.tokens ?? 0, draft.details, true, draft.usage);
      default: throw Error("Unsupported session boundary draft");
    }
  }

  function preview(drafts) {
    let source = manager;
    if (drafts.length) {
      source = sdk.SessionManager.inMemory(cwd, {}, [manager.getHeader(), ...manager.getBranch()]);
      for (const draft of drafts) appendDraft(source, draft);
    }
    const { entries: contextEntries, messages: contextMessages } = source.buildSessionProjection();
    const llmMessages = sdk.convertToLlm(contextMessages);
    const last = llmMessages.at(-1)?.role;
    return { contextEntries, contextMessages, llmMessages, pendingMessages: [],
      canContinue: agent.hasQueuedMessages() || (last && last !== "assistant" && llmMessages.some(m => m.role !== "system")) };
  }

  async function beforeSettle() {
    const outcome = failed(lastResponse) ? lastResponse.stopReason : "completed";
    if (outcome === "aborted") return false;
    if (!session.hasExtensionHandlers("agent_before_settle")) return agent.hasQueuedMessages();
    const boundary = await session.extensionRunner.emitBoundary({ type: "agent_before_settle", outcome }, preview);
    if (!current()) return false;
    for (const draft of boundary.entries) {
      const id = appendDraft(manager, draft);
      emit({ type: "entry_appended", entry: manager.getEntry(id) });
    }
    if (boundary.entries.length) session.refreshContext();
    return agent.hasQueuedMessages() || (boundary.continue && boundary.context.canContinue);
  }

  // Agent.continue() has no AgentSession post-run loop. Session subscriptions
  // still persist messages/tool results. Own the stop signal and settlement for
  // these explicit, message-free continuations only.
  async function continueTurn(signal) {
    const settings = session.settingsManager.getRetrySettings();
    let attempt = 0;
    while (!signal.aborted) {
      await agent.continue();
      if (signal.aborted || !failed(lastResponse) || lastResponse.stopReason !== "error" || !settings.enabled ||
          attempt >= settings.maxRetries || !isRetryableAssistantError(lastResponse) ||
          lastResponse.content.some(p => p.type === "toolCall")) break;
      const delayMs = settings.baseDelayMs * 2 ** attempt;
      emit({ type: "auto_retry_start", attempt: ++attempt, maxAttempts: settings.maxRetries, delayMs,
        errorMessage: lastResponse.errorMessage });
      try { await delay(delayMs, undefined, { signal }); }
      catch (error) { if (!signal.aborted) throw error; }
      if (!signal.aborted) omitFailure(false);
    }
    if (attempt) emit({ type: "auto_retry_end", attempt, success: !signal.aborted && !failed(lastResponse),
      ...(signal.aborted || failed(lastResponse) ? { finalError: signal.aborted ? "Retry cancelled" : lastResponse.errorMessage } : {}) });
  }

  function finish(receipt, error) {
    if (!current() || receipt.generation !== generation) return;
    try {
      appendDurably(manager, receiptType, { ...receipt, state: error ? "unknown" : "settled",
        ...(error ? { error: String(error) } : {}) });
    } catch {
      unconfirmed.add(receipt.operationID);
      report("receipt", "Recovery receipt persistence failed. Delivery is unknown; nothing will be resent.");
    }
  }

  async function execute(receipt, signal) {
    try {
      do { await continueTurn(signal); }
      while (current() && !signal.aborted && await beforeSettle() && !signal.aborted);
      if (!current()) return;
      seal();
      await session.extensionRunner.emit({ type: "agent_settled", aborted: signal.aborted });
      finish(receipt);
    } catch (error) {
      finish(receipt, error);
      report("recovery", String(error));
    } finally {
      active = undefined;
      lastResponse = undefined;
      if (current()) emit({ type: "agent_settled", aborted: signal.aborted });
    }
  }

  function accept(restart, token, id) {
    if (!current()) refuse("stale");
    const operationID = operationKey(id);
    if (!operationID || typeof token !== "string" || !/^[a-f0-9]{64}$/.test(token)) refuse("invalid");
    const previous = getRecoveryOperation(operationID);
    if (previous) {
      if (previous.token !== token || (previous.kind === "restart") !== restart) refuse("operation_conflict");
      return previous;
    }
    let grant;
    try {
      grant = checkpoint(restart);
      if (grant.token !== token) refuse("stale");
    } catch (error) {
      if (!restart) appendDurably(manager, receiptType, { sessionID, operationID, token, state: "refused",
        error: error.message, ...(grant && { failedEntryID: grant.failedEntryID }) });
      throw error;
    }
    const receipt = { operationID, token, sessionID, generation, leafID: manager.getLeafId(), state: "accepted",
      failedEntryID: restart ? grant.leafID : grant.failedEntryID, ...(restart && { kind: "restart" }) };
    // Acceptance must hit disk before even omitting provider context. A crash
    // between here and the terminal receipt is never permission to redeliver.
    appendDurably(manager, receiptType, receipt);
    const controller = new AbortController();
    active = { operationID, controller };
    try {
      omitFailure(restart);
      active.done = execute(receipt, controller.signal);
    } catch (error) {
      active = undefined;
      finish(receipt, error);
      throw error;
    }
    return { ...receipt };
  }

  return {
    getRecoveryState: () => state(false),
    getRestartRecovery: () => state(true),
    getRecoveryTranscript: () => transcript(branch()),
    getRecoveryOperation,
    recoverCheckpoint: (token, id) => accept(false, token, id),
    resumeSession: (token, id) => accept(true, token, id),
    get busy() { return Boolean(active); },
    async abort() {
      const run = active;
      if (run || !session.isStreaming || session.isCompacting) {
        run?.controller.abort();
        await session.abort();
        await run?.done;
        return;
      }
      // AgentSession.abort() also cancels the next agent_start until the next
      // *prompt*. A message-free continuation is not a prompt. Stop the actual
      // request instead. Park Agent's original queued objects (including images)
      // until settlement so its post-run loop cannot drain them after Stop.
      // AgentSession still owns the displayed queue and clear_queue semantics.
      const steering = [], followUp = [];
      function park() {
        if (!agent.hasQueuedMessages()) return;
        const { steeringMode, followUpMode } = agent;
        try {
          agent.steeringMode = agent.followUpMode = "all";
          // peek selects steering first, or follow-ups when steering is empty.
          const first = agent.peekQueuedMessages();
          agent.clearSteeringQueue();
          const follow = agent.peekQueuedMessages();
          if (first[0] !== follow[0]) steering.push(...first);
          followUp.push(...follow);
          agent.clearFollowUpQueue();
        } finally {
          agent.steeringMode = steeringMode;
          agent.followUpMode = followUpMode;
        }
      }
      const release = agent.subscribe(event => {
        if (event.type === "agent_start") agent.abort();
        if (event.type === "agent_end") park();
      });
      const watch = session.subscribe(event => {
        if (event.type === "queue_update" && !session.pendingMessageCount) {
          steering.length = followUp.length = 0;
        }
      });
      try {
        park();
        agent.abort();
        session.abortRetry();
        await session.waitForIdle();
      } finally {
        release();
        watch();
        if (current()) {
          park();
          for (const message of steering) agent.steer(message);
          for (const message of followUp) agent.followUp(message);
        }
      }
    },
    invalidate() { if (generation !== null) generation = randomUUID(); },
    dispose() {
      generation = null;
      unsubscribe();
      if (active) { active.controller.abort(); agent.abort(); }
    },
  };
}
