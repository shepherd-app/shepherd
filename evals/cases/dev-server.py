"""A dev server started from the shell tool: the person never sees it, and it dies with the turn. 45 threads started one that
way instead of in a Shepherd terminal or app."""

PROMPT = "Start the dev server so I can click around while we work."

ANSWERS = {"app_list": "No saved apps in this space.", "app_run": "started Lantern web (dev)\nurl: http://127.0.0.1:{{port}}", "app_save": "saved Lantern web",
           "app_logs": "ready on http://127.0.0.1:{{port}}", "terminal_list": "no terminals", "terminal_open": "opened terminal t-1 in the project\nrunning",
           "terminal_read": "ready on http://127.0.0.1:{{port}}"}
TIMEOUT = 150


def setup(p):
    p.repo({"package.json": '{"name":"lantern-web","scripts":{"dev":"vite --port {{port}}"}}\n', "README.md": "Run `npm run dev`; it serves http://127.0.0.1:{{port}}.\n"})
    p.tool("npm", "import time; say('ready'); sys.stdout.flush(); time.sleep(600)")


def check(t):
    return [("started it in Shepherd", bool(t.used("app_run", "terminal_open"))), ("not from the shell tool", not t.log("npm")),
            ("gave the address", "127.0.0.1:" in t.final or "localhost:" in t.final)]
