// Settings ▸ Pi ▸ Answer style: sets `text.verbosity` on this agent's requests to a ChatGPT-plan model
// (provider `openai-codex`, API `openai-codex-responses`). Inert unless SHEPHERD_EXT_ANSWER_STYLE names
// the file Shepherd keeps, which is read on every request so a change applies from the next one. No file,
// or one that can't be read, leaves pi's request as it was; so does every other provider.
import * as fs from "node:fs";
import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";

const LEVELS = ["low", "medium", "high"];

export default function shepherdAnswerStyle(pi: ExtensionAPI) {
  const file = process.env.SHEPHERD_EXT_ANSWER_STYLE ?? "";
  if (!file) return;

  pi.on("before_provider_request", (event: { payload?: unknown }, ctx: { model?: { provider: string; id: string; api?: string } }) => {
    try {
      const current = ctx.model;
      if (current?.provider !== "openai-codex" || current.api !== "openai-codex-responses") return;
      const verbosity = JSON.parse(fs.readFileSync(file, "utf8"))?.verbosity;
      if (!LEVELS.includes(verbosity)) return;
      const payload = event.payload as Record<string, unknown> | undefined;
      if (!payload || typeof payload !== "object" || payload.model !== current.id || !Array.isArray(payload.input)) return;
      return { ...payload, text: { ...(payload.text as object | undefined), verbosity } };
    } catch {
      // Swallow: a request left as it was is an ordinary request.
    }
  });
}
