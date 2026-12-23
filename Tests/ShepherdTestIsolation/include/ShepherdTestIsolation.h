#ifndef SHEPHERD_TEST_ISOLATION_H
#define SHEPHERD_TEST_ISOLATION_H

/// The per-process scratch root the load-time constructor created (see ShepherdTestIsolation.c).
/// Holds `support/` (SHEPHERD_SUPPORT_DIR), `bin/` (first on PATH; its `pi-engine` is
/// SHEPHERD_PI_ENGINE), `zdotdir/` (ZDOTDIR), `pi-agent/` (PI_CODING_AGENT_DIR), and `pi-decoy/`
/// (where the startup files' decoys point).
const char *shepherd_test_isolation_root(void);

/// A scratch root on the system disk whatever TMPDIR is, spelled without "/private", so every folder in it
/// also has a "/private/..." and a "/System/Volumes/Data/private/..." spelling. The process's own root when
/// that qualifies; otherwise made on the first call in the per-user temporary directory and removed when the
/// process exits. NULL if it could not be made.
const char *shepherd_test_isolation_system_root(void);

#endif
