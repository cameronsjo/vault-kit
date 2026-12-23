#!/usr/bin/env python3
"""Validate the proposed commit without changing the index or working tree.

The order matters. HEAD's secret scanner reads the staged snapshot first, before this script
imports or runs anything else from scripts/: those files may be part of the proposed commit,
and one that exits early would end the check with success. Until then only the standard
library is used, with scripts/ off the import path so a file there cannot stand in for it.
"""
import sys
import os  # loaded by Python at startup, so scripts/ cannot shadow it
SCRIPTS = os.path.dirname(os.path.abspath(__file__))
sys.path = [entry for entry in sys.path if os.path.abspath(entry or ".") != SCRIPTS]
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(subprocess.check_output(["git", "rev-parse", "--show-toplevel"], text=True).strip())


def head_scripts(temp):
    """HEAD's scripts/ written under temp, or None when HEAD has no scanner (a first commit).

    A throwaway index, so the commit's own index is not touched, and no hooks: checking out a
    path runs post-checkout.
    """
    if subprocess.run(["git", "rev-parse", "--verify", "--quiet", "HEAD"], cwd=ROOT,
                      capture_output=True).returncode:
        return None
    # check_output: an unreadable HEAD stops the commit instead of looking like a first one.
    if not subprocess.check_output(["git", "ls-tree", "HEAD", "--", "scripts/scan-secrets.py"], cwd=ROOT):
        return None
    tree = Path(temp) / "head"
    tree.mkdir()
    subprocess.run(["git", "-c", "core.hooksPath=/dev/null", f"--work-tree={tree}", "checkout", "--quiet",
                    "HEAD", "--", "scripts"], cwd=ROOT, check=True,
                   env={**os.environ, "GIT_INDEX_FILE": str(Path(temp) / "head-index")})
    return tree / "scripts"


def check_index():
    """The checks that need the Git index: whitespace, history, and path rules."""
    subprocess.run(["git", "diff", "--cached", "--check"], cwd=ROOT, check=True)
    subprocess.run([sys.executable, "scripts/check-history.py", "--staged"], cwd=ROOT, check=True)
    sys.path.insert(0, SCRIPTS)
    import vaultconf  # noqa: F401  (toolchain preflight)
    import importlib.util
    spec = importlib.util.spec_from_file_location("check_vault", ROOT / "scripts/check-vault.py")
    validator = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(validator)
    errors = validator.validate_git_paths(ROOT)
    if errors:
        raise SystemExit("\n".join(errors))


with tempfile.TemporaryDirectory(prefix="vault-staged-") as temp:
    snapshot, policy = Path(temp) / "snapshot", Path(temp) / "policy"
    # The scan policy (.gitleaks.toml, .gitleaksignore) comes from HEAD, not from the
    # snapshot: a commit must not be able to silence its own findings. A first commit has no
    # HEAD, so the template defaults apply. The scanner comes from HEAD for the same reason.
    reviewed = head_scripts(temp)
    scanner = str((reviewed or ROOT / "scripts") / "scan-secrets.py")
    subprocess.run([sys.executable, scanner, "export-policy", "HEAD", str(policy)], cwd=ROOT, check=True)
    subprocess.run(["git", "checkout-index", "--all", f"--prefix={snapshot}/"], cwd=ROOT, check=True)
    if reviewed:
        # make check below scans again with the staged scanner, so a change to it is exercised
        # before it is committed.
        print("Scanning the staged snapshot for secrets with HEAD's scanner.", flush=True)
        result = subprocess.run([sys.executable, scanner, "dir"], cwd=snapshot,
                                env={**os.environ, "SECRETS_POLICY": str(policy)})
        if result.returncode:
            raise SystemExit(result.returncode)
    check_index()
    print("Checking the staged snapshot (not unstaged files).", flush=True)
    # The snapshot is exactly the staged index, so check-vault.py's redaction scan and a
    # gitleaks scan of the directory both read what this commit would record. It has no
    # .git, so the secret scan runs in dir mode rather than git --staged.
    # HEAD's deny list too, so a commit that empties [redaction] deny is checked against the
    # list it removes. A first commit has none to compare with and uses its own.
    head_toml = policy / "vault.toml"
    deny_from = [f"DENY_FROM={head_toml}"] if head_toml.is_file() else []
    # The snapshot has no .venv, so pass this interpreter on: as PYTHON for the Makefile, and
    # first on PATH for the scripts and tools the check starts.
    env = {**os.environ, "PATH": os.pathsep.join([os.path.dirname(sys.executable), os.environ.get("PATH", "")])}
    result = subprocess.run(["make", "check", f"PYTHON={sys.executable}", "SECRETS_MODE=dir", f"SECRETS_POLICY={policy}", *deny_from],
                            cwd=snapshot, env=env)
    if result.returncode:
        raise SystemExit(result.returncode)
