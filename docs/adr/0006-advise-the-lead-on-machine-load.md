# Advise the Orchestrator about load without imposing a team size

A large team reading code can cost the Mac less than a few engineers running simultaneous builds. Shepherd should report rising pressure and recovery to the Orchestrator, which decides whether to defer, redistribute or continue work. This accepts the risk of a slow response in exchange for keeping scheduling with the lead; it neither adds a fixed headcount nor overrides existing host or provider limits.

Replaced by [0010](0010-orchestrators-are-threads.md).
