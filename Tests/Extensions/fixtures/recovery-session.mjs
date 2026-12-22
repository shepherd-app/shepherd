// Exercise the same composition as the RPC host, against either stock SDK
// entry. Nothing is installed on AgentSession or its prototype.
import { createRecovery } from "../../../Extensions/shepherd-pi/recovery.mjs";
export { recoveryExtension } from "../../../Extensions/shepherd-pi/recovery.mjs";

export function recoverySession(sdk, session, cwd) {
  const listeners = new Set();
  const emit = event => { for (const listener of listeners) listener(event); };
  const recovery = createRecovery({ sdk, session, cwd, emit });
  const unsubscribe = session.subscribe(emit);
  const changing = action => (...args) => { recovery.invalidate(); return action.call(session, ...args); };
  return {
    getRecoveryOperation: recovery.getRecoveryOperation,
    getRecoveryState: recovery.getRecoveryState,
    getRecoveryTranscript: recovery.getRecoveryTranscript,
    getRestartRecoveryState: recovery.getRestartRecovery,
    recoverCheckpoint: recovery.recoverCheckpoint,
    resumeSession: recovery.resumeSession,
    abort: recovery.abort,
    dispose() { unsubscribe(); recovery.dispose(); session.dispose(); },
    subscribe(listener) { listeners.add(listener); return () => listeners.delete(listener); },
    get isIdle() { return !recovery.busy && session.isIdle; },
    get isRetrying() { return session.isRetrying; },
    get thinkingLevel() { return session.thinkingLevel; },
    get sessionId() { return session.sessionId; },
    sessionManager: session.sessionManager,
    bindExtensions: session.bindExtensions.bind(session),
    getToolDefinition: session.getToolDefinition.bind(session),
    prompt: session.prompt.bind(session),
    compact: session.compact.bind(session),
    navigateTree: changing(session.navigateTree),
    setModel: changing(session.setModel),
    setThinkingLevel: changing(session.setThinkingLevel),
    reload: changing(session.reload),
  };
}
