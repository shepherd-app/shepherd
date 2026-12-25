"""Importing this module removes ambient SHEPHERD_*, PI_* and GIT_* variables from the test process.

A Shepherd agent thread exports variables such as SHEPHERD_BUILD_WRAPPER that scripts/ read, so
exact-command assertions would otherwise depend on who runs the suite. Tests about one of these
variables set it themselves (patch.dict). A Git hook or `git rebase --exec` exports GIT_DIR, which would point a
test's fixture commands at the real repository. It also makes shutil.rmtree refuse anything outside a temporary
folder or .build, so a test can't delete the person's files that way. Import this first in every test_*.py.
"""
import os
import pwd
import shutil
import tempfile

# Variables a runner sets on purpose. release-build.yml sets SHEPHERD_ENGINE_SMOKE for test_pi_engine_sdk.py.
RUNNER_ALLOWED = {"SHEPHERD_ENGINE_SMOKE"}

for _name in [n for n in os.environ if n.startswith(("SHEPHERD_", "PI_", "GIT_")) and n not in RUNNER_ALLOWED]:
    del os.environ[_name]

_rmtree = shutil.rmtree
# A TMPDIR that is, holds or is inside the home folder is no scratch folder.
_home = os.path.join(os.path.realpath(pwd.getpwuid(os.getuid()).pw_dir), "")
_scratch = tuple(d for d in (os.path.join(os.path.realpath(t), "") for t in (tempfile.gettempdir(), "/tmp"))
                 if not d.startswith(_home) and not _home.startswith(d))
# Some tests keep a scratch folder in the checkout's build output.
_scratch += (os.path.join(os.path.realpath(os.path.join(os.path.dirname(__file__), "../../.build")), ""),)


def _rmtree_scratch_only(path, *args, **kwargs):
    # Not abspath: it drops "link/.." as text, while the delete follows the link first.
    text = os.fsdecode(path)
    parent, name = os.path.split(text)
    real = os.path.realpath(text) if name in ("", ".", "..") else os.path.join(os.path.realpath(parent or "."), name)
    if kwargs.get("dir_fd") is None and not real.startswith(_scratch):
        raise PermissionError(f"refusing to delete {path}: not inside a temporary folder")
    return _rmtree(path, *args, **kwargs)


_rmtree_scratch_only.avoids_symlink_attacks = _rmtree.avoids_symlink_attacks
shutil.rmtree = _rmtree_scratch_only
