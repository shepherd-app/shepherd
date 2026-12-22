# Shepherd

## Orchestration

**Orchestrator**:
A thread that hands work to threads of its own and gets what they make merged. The person directs it in conversation, and can open and write in any thread it dispatched to.

**Work**:
One thing an **Orchestrator** dispatched, numbered W1, W2 and so on: a change, research, or a review of other work. A change has its own branch and pull request.

**Dispatch**:
Starting a thread for a piece of **Work**. An **Orchestrator** dispatches every change, however small, rather than making it.

**In review**:
**Work** whose thread finished a turn and waits for the **Orchestrator** to merge it, send it back or have it reviewed.

**Merged**:
GitHub says the pull request is merged. An agent saying so is not enough.

**Approved model**:
A model the person said **Work** may move to when a provider's limit is reached.

**Stop**:
The person's halt on an **Orchestrator** and everything it dispatched. Nothing more starts until they resume it or write to it again.
