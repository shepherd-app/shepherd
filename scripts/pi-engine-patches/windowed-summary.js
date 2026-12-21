import { isContextOverflow } from "@earendil-works/pi-ai";
import { combineUsage } from "../usage-totals.js";

// A switch can leave even one tool result larger than the new window. Split the
// serialized conversation, never the session entries. Only the final response
// reaches pi's checkpoint writer.
export async function windowedSummary(model, conversation, previous, render, complete, signal) {
    const window = model.contextWindow;
    const reserve = Math.min(model.maxTokens || 16384, 16384, Math.floor(window / 4));
    let usage;
    let offset = 0;
    do {
        signal?.throwIfAborted();
        const overhead = Buffer.byteLength(render("", previous));
        // Estimate two UTF-8 bytes per token, charging the prompt and running
        // summary at one per byte. Provider tokenization can still be denser.
        const budget = window - reserve - 1024 - overhead;
        if (budget <= 0) throw new Error("Compaction instructions and prior summary exceed the model window");
        let size = Math.min(conversation.length - offset, budget * 2);
        while (true) {
            let end = offset + size;
            if (end < conversation.length && /[\uD800-\uDBFF]/.test(conversation[end - 1])) end--;
            if (end === offset && offset < conversation.length) throw new Error("Model window too small for compaction");
            const part = conversation.slice(offset, end);
            if (Buffer.byteLength(part) > budget * 2) {
                size = Math.floor(size / 2);
                continue;
            }
            const response = await complete(render(part, previous), offset || end < conversation.length ? reserve : undefined);
            signal?.throwIfAborted();
            if (response.stopReason === "error" && isContextOverflow(response, window) && size > 1) {
                size = Math.floor(size / 2);
                continue;
            }
            if (response.stopReason !== "stop" || response.content.some(block => block.type === "toolCall")) {
                if (response.stopReason === "aborted") throw new Error("Compaction aborted");
                return response; // pi reports provider, length and tool-call failures
            }
            previous = response.content.filter(block => block.type === "text").map(block => block.text).join("\n");
            if (!previous.trim()) throw new Error("Compaction returned an empty summary");
            usage = usage ? combineUsage(usage, response.usage) : response.usage;
            offset = end;
            if (offset === conversation.length) return { ...response, usage };
            break;
        }
    } while (offset < conversation.length);
}
