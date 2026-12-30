"""Run a project's agreed checks and keep resumable evidence outside its files."""

from __future__ import annotations

import argparse
import fcntl
import hashlib
import json
import os
import re
import socket
import subprocess
import sys
import tempfile
import time
from pathlib import Path

sys.dont_write_bytecode = True


def require(condition, message):
    if not condition:
        raise ValueError(message)


def git(*args):
    return subprocess.run(
        ["git", "--no-optional-locks", *args], check=True, stdout=subprocess.PIPE
    ).stdout


def sha():
    return git("rev-parse", "--verify", "HEAD").decode().strip()


def file_digest(path):
    digest = hashlib.sha256()
    with path.open("rb") as src:
        for block in iter(lambda: src.read(1 << 20), b""):
            digest.update(block)
    return digest.hexdigest()


def safe_path(name):
    require(isinstance(name, str) and name and "\x00" not in name, "Invalid path")
    p = Path(name)
    require(
        not p.is_absolute() and p.parts and not {".git", ".."}.intersection(p.parts),
        "Expected a project-relative path",
    )
    require(all(not x.is_symlink() for x in (p, *p.parents)), "Linked path rejected")
    return p


def paths(names):
    require(isinstance(names, list), "Expected a list of paths")
    return [safe_path(n) for n in names]


def protected(plan):
    # Pin the accepted bytes, including a new test that has not been committed yet.
    result = {}
    for p in paths(plan.get("protect", [])):
        require(p.exists(), f"Missing acceptance baseline: {p}")
        files = [p] if p.is_file() else sorted(p.rglob("*"))
        for f in files:
            if "__pycache__" in f.parts or f.suffix == ".pyc":
                continue
            require(not f.is_symlink(), f"Linked baseline: {f}")
            if f.is_file():
                result[str(f)] = file_digest(f)
        require(
            any(p == Path(k) or p in Path(k).parents for k in result),
            f"Empty acceptance baseline: {p}",
        )
    return result


def inspect_source(content_checks=False):
    head = sha()
    flags = git("ls-files", "-v", "-z").split(b"\0")
    require(
        not any(row and (row.startswith(b"S ") or row[:1].islower()) for row in flags),
        "Unverified index flags: assume-unchanged or skip-worktree",
    )
    changes = git("status", "--porcelain=v1", "-z", "--untracked-files=all")
    result = {"sha": head, "dirty": bool(changes)}
    tree = None
    if changes:
        digest = hashlib.sha256(changes)
        digest.update(git("diff", "--no-ext-diff", "--no-textconv", "--binary", "HEAD"))
        untracked = git("ls-files", "--others", "--exclude-standard", "-z")
        for raw in untracked.split(b"\0"):
            if raw:
                p = Path(os.fsdecode(raw))
                require(p.is_file() or p.is_symlink(), "Untracked directory or special file")
                digest.update(raw + b"\0")
                digest.update(os.readlink(raw) if p.is_symlink() else file_digest(p).encode())
        result["changes"] = digest.hexdigest()
        # The HEAD diff alone cannot distinguish a fully staged change from a partial one.
        if content_checks and not untracked and not git(
            "diff-files", "--name-only", "--ignore-submodules=none", "-z"
        ):
            tree = git("write-tree").decode().strip()
    return result, tree


def snapshot():
    return inspect_source()[0]


def command(argv):
    require(
        isinstance(argv, list)
        and argv
        and all(isinstance(a, str) and "\x00" not in a for a in argv)
        and argv[0].strip(),
        "Each command must be a nonempty argument array",
    )


def validate(plan):
    require(
        isinstance(plan, dict)
        and not set(plan) - {
            "goal", "checks", "protect", "release", "exempt", "controls", "content_checks"
        },
        "Unknown plan field",
    )
    require(isinstance(plan.get("goal"), str) and plan["goal"].strip(), "Missing goal")
    checks = plan.get("checks")
    require(isinstance(checks, dict) and checks, "At least one check is required")
    for name, argv in checks.items():
        require(name.strip(), "Empty check name")
        command(argv)
    content = plan.get("content_checks", [])
    require(
        isinstance(content, list)
        and all(isinstance(name, str) and name in checks for name in content)
        and len(set(content)) == len(content),
        "content_checks must list distinct check names",
    )
    controls = plan.get("controls", {})
    require(
        isinstance(controls, dict) and controls.keys() <= checks.keys(),
        "Each negative control must name a required check",
    )
    for case in controls.values():
        require(
            isinstance(case, dict)
            and set(case) == {"argv", "exit"}
            and type(case["exit"]) is int
            and 0 < case["exit"] < 126
            and case["exit"] != 77,
            "A negative control needs argv and the expected rejection code",
        )
        command(case["argv"])
    exempt = plan.get("exempt", {})
    require(
        isinstance(exempt, dict)
        and not checks.keys() & exempt.keys()
        and all(k.strip() and isinstance(v, str) and v.strip() for k, v in exempt.items()),
        "Exemptions require distinct names and reasons",
    )
    paths(plan.get("protect", []))
    if "release" in plan:
        r = plan["release"]
        require(
            isinstance(r, dict)
            and set(r) <= {"mode", "files", "probe", "branch", "target"}
            and r.get("mode") in ("deploy", "deploy-local"),
            "Invalid release settings",
        )
        require(paths(r.get("files", [])), "Specify files delivered to the target")
        command(r.get("probe"))
        branch = r.get("branch")
        require(
            isinstance(branch, str) and re.fullmatch(r"[a-zA-Z0-9][\w./-]*", branch),
            "Declare the release branch",
        )
        if r["mode"] == "deploy-local":
            require(
                isinstance(r.get("target"), str) and Path(r["target"]).is_absolute(),
                "deploy-local requires an absolute destination",
            )
        else:
            require("target" not in r, "deploy uses the project's deploy.cfg")


def unique(pairs):
    obj = dict(pairs)
    require(len(obj) == len(pairs), "Duplicate JSON key")
    return obj


def save(path, data):
    with tempfile.NamedTemporaryFile(
        dir=path.parent, mode="w", encoding="utf-8", delete=False
    ) as f:
        try:
            json.dump(data, f, ensure_ascii=False, sort_keys=False)
            f.flush()
            os.fsync(f.fileno())
            os.replace(f.name, path)
        finally:
            Path(f.name).unlink(missing_ok=True)


def run_command(argv, env=None):
    try:
        return subprocess.run(argv, env=env, check=False).returncode
    except OSError as exc:
        print(f"Cannot start check: {exc.strerror}", file=sys.stderr)
        return 127


def run_check(argv, expected, verbose):
    if verbose:
        return run_command(argv)
    try:
        with subprocess.Popen(argv, stdout=subprocess.PIPE, stderr=subprocess.STDOUT) as proc:
            tail = b""
            for block in iter(lambda: proc.stdout.read(4096), b""):
                tail = (tail + block)[-4096:]
            rc = proc.wait()
    except OSError as exc:
        print(f"Cannot run check: {exc.strerror}", file=sys.stderr)
        return 127
    if rc != expected and tail:
        print(b"\n".join(tail.splitlines()[-20:]).decode(errors="replace"), file=sys.stderr)
    return rc


def same_worktree(entry):
    return entry.get("host") == socket.gethostname() and entry.get("worktree") == str(Path.cwd())


def report(data, source):
    plan = data["plan"]
    try:
        valid = protected(plan) == data["baseline"]
    except (ValueError, OSError):
        valid = False
    answer = {
        "goal": plan["goal"],
        "source": source,
        "baseline_ok": valid,
        "exempt": plan.get("exempt", {}),
        "checks": {},
    }
    for name in plan["checks"]:
        item = data["results"].get(name, {"status": "NOT_RUN"}).copy()
        item["argv"] = plan["checks"][name]
        if name in plan.get("controls", {}):
            item["control"] = plan["controls"][name]
        changed_worktree = name in plan.get("content_checks", []) and not same_worktree(item)
        if "source" in item and (item["source"] != source or not valid or changed_worktree):
            item["status"] = "STALE"
        elif item["status"] == "RUNNING":
            item["status"] = "INTERRUPTED"
        answer["checks"][name] = item
    missing = [n for n, c in answer["checks"].items() if c["status"] != "PASS"]
    release = data.get("release", {"status": "NOT_RUN"}).copy()
    if "release" in plan:
        if "source" in release and (release["source"] != source or not valid):
            release["status"] = "STALE"
        elif release["status"] == "RUNNING":
            release["status"] = "INTERRUPTED"
        answer["release"] = release
    if not valid:
        next_step = "review changed acceptance baseline"
    elif missing:
        next_step = "run"
    elif "release" in plan and release["status"] != "PASS":
        next_step = "publish" if not source["dirty"] else "commit and run"
    else:
        next_step = "done"
    answer.update(pending=missing, next=next_step, done=next_step == "done")
    return answer


def show(state, as_json):
    if as_json:
        print(json.dumps(state, ensure_ascii=False))
        return
    print(state["goal"])
    print("Source:", state["source"]["sha"], "dirty" if state["source"]["dirty"] else "clean")
    for name, item in state["checks"].items():
        print(item["status"], name)
    for name, reason in state["exempt"].items():
        print("EXEMPT", name, reason)
    if "release" in state:
        print(state["release"]["status"], "release")
    print("Next:", state["next"])


def run_checks(path, data, fresh, verbose):
    plan = data["plan"]
    content = set(plan.get("content_checks", [])) - plan.get("controls", {}).keys()
    source, tree = inspect_source(bool(content))
    current = report(data, source)
    require(current["baseline_ok"], "Acceptance baseline changed. Review it before proceeding.")
    commit = None
    for name, argv in plan["checks"].items():
        if not fresh and name not in current["pending"]:
            continue
        data.pop("release", None)
        prior = data["results"].get(name, {})
        if (not fresh and not source["dirty"] and name in content
                and prior.get("status") == "PASS" and prior.get("staged_tree")
                and prior["source"]["dirty"] and same_worktree(prior)):
            if commit is None:
                commit = git("show", "-s", "--format=%T %P", source["sha"]).decode().split()
            if commit == [prior["staged_tree"], prior["source"]["sha"]]:
                prior.update(reused_from=prior["source"], source=source)
                save(path, data)
                print("REUSED", name, "from", prior["staged_tree"], flush=True)
                continue
        entry = {
            "status": "RUNNING",
            "source": source,
            "host": socket.gethostname(),
            "started": int(time.time()),
        }
        if name in plan.get("content_checks", []):
            entry["worktree"] = str(Path.cwd())
        data["results"][name] = entry
        save(path, data)
        print("RUN", name, flush=True)
        started = time.monotonic()
        rc = run_check(argv, 0, verbose)
        entry.update(exit=rc, status={0: "PASS", 77: "SKIPPED"}.get(rc, "FAIL"))
        case = plan.get("controls", {}).get(name)
        if case and rc == 0:
            print("CONTROL", name, flush=True)
            entry["control_exit"] = run_check(case["argv"], case["exit"], verbose)
            if entry["control_exit"] != case["exit"]:
                entry["status"] = "FAIL"
        entry["finished"] = int(time.time())
        if (source, tree) != inspect_source(bool(content)) or protected(plan) != data["baseline"]:
            entry["status"] = "STALE"
            save(path, data)
            raise ValueError("Source or acceptance baseline changed during checks")
        if tree and name in content and entry["status"] == "PASS":
            entry["staged_tree"] = tree
        save(path, data)
        print(entry["status"], name, f"{time.monotonic() - started:.2f}s", flush=True)
    final = report(data, source)
    show(final, False)
    return int(bool(final["pending"]))


def destination(release):
    if release["mode"] == "deploy-local":
        target = Path(release["target"]).resolve(strict=True)
        require(
            target != Path.cwd()
            and Path.cwd() not in target.parents
            and target not in Path.cwd().parents,
            "Deployment directories overlap",
        )
        return str(target)
    # Match the standard manage.sh fields. Do not interpolate shell expressions.
    values = {}
    for line in safe_path("config/deploy.cfg").read_text().splitlines():
        key, sep, value = line.partition("=")
        if sep and key.strip() in ("ssh_target", "remote_path"):
            require(
                key == key.lstrip()
                and key.strip() not in values
                and re.fullmatch(r"[a-zA-Z0-9_@./-]+", value.strip()),
                "Ambiguous deploy.cfg",
            )
            values[key.strip()] = value.strip()
    require(len(values) == 2, "Expected ssh_target and remote_path in config/deploy.cfg")
    return values["ssh_target"] + ":" + values["remote_path"]


def release_ready(data, source, target):
    r = data["plan"]["release"]
    require(
        not source["dirty"] and snapshot() == source, "Release requires the clean checked commit"
    )
    state = report(data, source)
    require(state["baseline_ok"] and not state["pending"], "Run all agreed checks first")
    require(destination(r) == target, "Deployment destination changed")
    branch = r["branch"]
    require(git("branch", "--show-current").decode().strip() == branch, "Wrong release branch")
    head = git("ls-remote", "--exit-code", "origin", "refs/heads/" + branch).split()
    require(head and head[0].decode() == source["sha"], "Remote branch does not match checked SHA")
    for name in ("manage.sh", ".rsync-exclude"):
        f = safe_path(name)
        require(f.is_file() and f.stat().st_size > 0, f"Missing or empty {name}")
        git("ls-files", "--error-unmatch", "--", name)


def preview(argv):
    result = subprocess.run(
        [*argv[:2], "-d", *argv[2:]], check=False, stdout=subprocess.PIPE, stderr=subprocess.STDOUT
    )
    require(result.returncode == 0, "Deployment preview failed")
    protected_names = {b".git", b".env", b"config", b"runtime", b"run", b"data", b"logs"}
    for line in result.stdout.splitlines():
        name = re.sub(rb"^(?:\*deleting|deleting|[<>ch.][fdLDS][^\s]{9})\s+", b"", line.strip())
        name = name.removeprefix(b"./").split(b"/", 1)[0]
        require(name not in protected_names, "Deployment preview includes protected paths")


def publish(path, data, confirm, repair):
    from release_guard import guard

    require("release" in data["plan"], "No release was agreed for this task")
    r = data["plan"]["release"]
    source = snapshot()
    rev = source["sha"]
    target = destination(r)
    release_ready(data, source, target)
    files = {}
    for f in paths(r["files"]):
        require(f.is_file(), "Expected a regular published file")
        expected = hashlib.sha256(git("cat-file", "blob", f"{rev}:{f}")).hexdigest()
        require(expected == file_digest(f), f"Working file differs from commit: {f}")
        files[str(f)] = expected
    with guard(target, rev) as lease:
        if lease.previous and lease.previous != rev:
            git("merge-base", "--is-ancestor", lease.previous, rev)
        release_ready(data, source, target)
        event = {
            "status": "RUNNING",
            "source": source,
            "started": int(time.time()),
            "host": socket.gethostname(),
            "target": target,
            "files": files,
        }
        data["release"] = event
        save(path, data)
        try:
            if not confirm and (lease.previous != rev or repair):
                argv = ["./manage.sh", r["mode"]]
                if r["mode"] == "deploy-local":
                    argv.append(target)
                if not lease.previous or git(
                    "diff", "--name-only", lease.previous, rev, "--", ".rsync-exclude", "manage.sh"
                ):
                    preview(argv)
                    release_ready(data, source, target)
                    event["preview"] = "PASS"
                require(run_command(argv) == 0, "Deploy command failed")
            lease.verify(files)
            env = dict(os.environ, HARNESS_RELEASE_TARGET=target)
            env.pop("HARNESS_RELEASE_SHA", None)
            probe = subprocess.run(r["probe"], env=env, stdout=subprocess.PIPE, check=False)
            require(probe.returncode == 0, "Live probe failed")
            require(
                [line for line in probe.stdout.splitlines() if line.strip()][-1:] == [rev.encode()],
                "Live probe did not confirm the running revision",
            )
            release_ready(data, source, target)
            lease.record()
            event["status"] = "PASS"
        except BaseException:
            event["status"] = "FAIL"
            raise
        finally:
            event["finished"] = int(time.time())
            save(path, data)
    print("Verified release", rev)
    return 0


def main():
    parser = argparse.ArgumentParser(description="Verify a Git project and resume a saved task.")
    actions = parser.add_subparsers(dest="action", required=True)
    actions.add_parser("list", help="List task IDs and goals saved in this checkout.")
    for name, desc in [
        ("start", "Freeze a JSON plan and optional acceptance files."),
        ("run", "Run pending checks. Exit 77 means skipped, not passed."),
        ("status", "Show evidence and next action. Exit 1 if incomplete."),
        ("publish", "Deploy a checked revision and verify it on the target."),
    ]:
        sub = actions.add_parser(name, help=desc, description=desc)
        sub.add_argument("task", help="Unique task ID in this repository")
        if name == "start":
            sub.add_argument("plan", help="JSON plan path or - for stdin")
        elif name == "run":
            sub.add_argument("--fresh", action="store_true", help="Rerun every check")
            sub.add_argument("--verbose", action="store_true", help="Stream all check output")
        elif name == "status":
            sub.add_argument("--json", action="store_true", help="Print the full receipt")
        else:
            mode = sub.add_mutually_exclusive_group()
            mode.add_argument("--confirm", action="store_true", help="Verify without deploying")
            mode.add_argument("--repair", action="store_true", help="Redeploy a recorded SHA")
    args = parser.parse_args()
    if args.action != "list":
        require(re.fullmatch(r"[a-zA-Z0-9][a-zA-Z0-9._-]{0,79}", args.task), "Invalid task ID")
    if args.action == "start":
        raw = sys.stdin.read() if args.plan == "-" else Path(args.plan).read_text()
        plan = json.loads(raw, object_pairs_hook=unique)
        validate(plan)
    os.chdir(os.fsdecode(git("rev-parse", "--show-toplevel").rstrip(b"\n")))
    store = Path(os.fsdecode(git("rev-parse", "--git-common-dir").rstrip(b"\n"))) / "delivery"
    if args.action == "list":
        for task in sorted(store.glob("*.json")):
            print(task.stem, json.loads(task.read_text())["plan"]["goal"])
        return 0
    store.mkdir(mode=0o700, exist_ok=True)
    path = store / (args.task + ".json")
    with path.with_suffix(".lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        if args.action == "start":
            require(not path.exists(), "Task already exists. Use run or choose a new ID.")
            save(path, {"plan": plan, "baseline": protected(plan), "results": {}})
            print("Saved task", args.task)
            return 0
        require(path.is_file(), "Unknown task. Run start first.")
        data = json.loads(path.read_text(), object_pairs_hook=unique)
        validate(data["plan"])
        if args.action == "run":
            return run_checks(path, data, args.fresh, args.verbose)
        if args.action == "publish":
            return publish(path, data, args.confirm, args.repair)
        state = report(data, snapshot())
        show(state, args.json)
        return int(not state["done"])


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (OSError, ValueError, RuntimeError, subprocess.CalledProcessError) as exc:
        sys.exit(f"delivery: {exc}")
