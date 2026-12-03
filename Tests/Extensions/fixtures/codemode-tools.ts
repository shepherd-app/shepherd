// A 1x1 PNG.
const PIXEL = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg";

export default function (pi) {
  for (const name of ["ping", "blocked", "halt"]) {
    pi.registerTool({
      name, label: name, description: "Local codemode test tool", parameters: { type: "object", properties: {} },
      async execute() { return { content: [{ type: "text", text: name === "ping" ? "pong" : "EXECUTED BLOCKED TOOL" }], details: {} }; },
    });
  }
  pi.on("tool_call", (event) => event.toolName === "blocked" ? { block: true, reason: "approval denied" }
    : event.toolName === "halt" ? { block: true, reason: "A hook stopped the agent.", terminate: true } : undefined);
  // A screenshot-like tool (its image is what a direct call would show the model) and a wait that reports the timeout it got.
  pi.registerTool({
    name: "snap", label: "snap", description: "Local codemode test tool returning an image", parameters: { type: "object", properties: { n: { type: "number" } } },
    async execute(_id, params) { return { content: [{ type: "text", text: `snap ${params.n ?? 0}` }, { type: "image", data: PIXEL, mimeType: "image/png" }], details: {} }; },
  });
  pi.registerTool({
    name: "hold", label: "hold", description: "Local codemode test wait", parameters: { type: "object", properties: { timeoutSeconds: { type: "number" } } },
    async execute(_id, params) { return { content: [{ type: "text", text: `timeoutSeconds=${params.timeoutSeconds}` }], details: {} }; },
  });
}
