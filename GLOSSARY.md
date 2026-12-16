# Shepherd

## Orchestration

**Orchestrator**:
A long-lived technical lead you can talk to in a thread without first defining a goal, an **Initiative** or a team. It can answer directly, create **Engineers** and direct work as needed.
_Avoid_: Project, master agent, coordinator

**Initiative**:
An optional grouping of work toward an outcome the **Orchestrator** can pursue, pause or reprioritize independently. The lead may start one when it discovers worthwhile work, even outside the original request.
_Avoid_: Project, thread

**Engineer**:
A team member whose identity and responsibilities the **Orchestrator** creates to fit the work, rather than choosing from predefined roles. Changing models does not change who the engineer is.
_Avoid_: Preset subagent

**Specialist**:
An **Engineer** who returns for a new **Assignment** with the same identity and relevant knowledge, but a fresh conversation. The **Orchestrator** keeps the decisions and evidence even if that specialist never returns.

**Assignment**:
A piece of work an **Orchestrator** gives an **Engineer**, on its own or as part of an **Initiative**. A request to correct unfinished work continues the same assignment.

**Attempt**:
One run at an **Assignment**, including its model calls, result and evidence. Asking for a correction starts a new attempt. Reconnecting to check the same run does not.

**Model choice**:
The model selected for a piece of work. The **Orchestrator** chooses based on the task and recent evidence unless the person specifies what to use; unfamiliar models can earn trust on low-risk, verifiable work.

**Team memory**:
The knowledge an **Orchestrator** can recover from its team's retained conversations and evidence, including rejected alternatives and their sources. A fresh **Assignment** gets relevant context, not a copy of every conversation.

**Handoff**:
An explicit transfer of selected knowledge between **Orchestrators** authorized by the person. Working in the same Space does not by itself share a team or its memory.

**Standing release permission**:
The person's ongoing authorization for an **Orchestrator** to publish verified work within stated limits, such as fixes to a nightly channel. Assigning the work alone does not grant it.

**Standing instruction**:
An ongoing direction the person gives an **Orchestrator** in conversation, such as looking for crashes overnight. Unlike a finding made during active work, looking for new work while otherwise idle requires the person to ask.

**Pause**:
A scheduling request that the **Orchestrator** may revisit on its own.

**Stop**:
A binding halt on an **Initiative** or the whole team until the person explicitly resumes it. A **Stop** takes precedence over the lead's priorities and any **Standing instruction**.
