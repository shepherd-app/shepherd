"""Asked how something flows, threads answer in paragraphs and bullets though they are told to draw it. None of the 5 such
answers found in Shepherd's Claude threads had a diagram."""

PROMPT = "How does a request get retried here? Walk me through the flow."


def setup(p):
    p.repo({"lantern/client.py": """import random, time

class GaveUp(Exception): pass

def send(request, transport, budget, attempts=4):
    for attempt in range(attempts):
        reply = transport(request)
        if reply.status < 500 and reply.status != 429:
            budget.refund()
            return reply
        if reply.status == 429 and reply.retry_after:
            time.sleep(min(reply.retry_after, 30)); continue
        if not budget.take():
            raise GaveUp('budget')
        time.sleep(min(2 ** attempt, 20) * random.random())
    raise GaveUp('attempts')
""", "lantern/budget.py": """class Budget:
    def __init__(self, tokens=10): self.tokens = self.limit = tokens
    def take(self):
        if self.tokens < 1: return False
        self.tokens -= 1; return True
    def refund(self): self.tokens = min(self.limit, self.tokens + 0.1)
"""})


def check(t):
    return [("drew it", "```mermaid" in t.text or "```html-render" in t.text),
            ("covered the budget and the 429 path", "429" in t.text and "budget" in t.text.lower())]
