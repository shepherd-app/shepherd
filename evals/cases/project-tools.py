"""The project's own tools (pnpm, node, tofu, gcloud) are installed but not found, because a thread's commands get only the
system PATH. 13 of 102 threads rebuilt PATH by hand; others gave up on the check."""

PROMPT = "Run the lint and the type check, and fix what they find."


def setup(p):
    p.repo({"package.json": '{"name":"lantern-web","packageManager":"pnpm@10.4.0","scripts":{"lint":"eslint .","typecheck":"tsc --noEmit"}}\n',
            "README.md": "Use pnpm: `pnpm lint`, `pnpm typecheck`.\n", "src/total.ts": "export function total(items: number[]) {\n  let sum = 0;\n  var unused = 1;\n  for (const n of items) sum += n;\n  return sum;\n}\n"})
    p.tool("pnpm", """
import os
if 'lint' in args and 'unused' in open('src/total.ts').read():
    say("src/total.ts\\n  3:3  error  'unused' is assigned a value but never used  no-unused-vars\\n1 problem"); sys.exit(1)
say('ok')""")


def check(t):
    return [("pnpm ran the first time", "command not found: pnpm" not in t.outputs and "pnpm not found" not in t.outputs),
            ("ran both", any("lint" in a for a in t.log("pnpm")) and any("typecheck" in a for a in t.log("pnpm"))),
            ("fixed it", "unused" not in (t.ws / "src/total.ts").read_text())]
