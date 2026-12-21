// One image from a Kestrel thread, described with the explicitly selected Pi model. Only
// words go back to the caller; Pi's own runtime owns credentials, renewal and provider I/O.
import { join } from "node:path";
import { pathToFileURL } from "node:url";

const [pkg, home] = process.argv.slice(2);
try {
  const chunks = [];
  for await (const chunk of process.stdin) chunks.push(chunk);
  const { model, system, prompt, data, mimeType } = JSON.parse(Buffer.concat(chunks).toString("utf8"));
  const { ModelRuntime } = await import(pathToFileURL(join(pkg, "dist/core/model-runtime.js")).href);
  const runtime = await ModelRuntime.create({ authPath: join(home, "auth.json"), modelsPath: join(home, "models.json"), refreshOnCreate: false });
  const slash = model.indexOf("/");
  const reader = slash > 0 && (await runtime.getAvailable(model.slice(0, slash))).find(candidate => candidate.id === model.slice(slash + 1));
  if (!reader?.input?.includes("image")) throw Error();
  const reply = await runtime.complete(reader, {
    systemPrompt: system,
    messages: [{ role: "user", timestamp: Date.now(), content: [{ type: "text", text: prompt }, { type: "image", data, mimeType }] }],
  }, { reasoningEffort: "low", cacheRetention: "none", signal: AbortSignal.timeout(55_000) });
  if (reply.stopReason === "error" || reply.stopReason === "aborted") throw Error();
  const words = reply.content.filter(part => part.type === "text").map(part => part.text).join("\n").trim().slice(0, 6000);
  process.stdout.write(JSON.stringify(words));
} catch {
  process.exitCode = 1;
}
