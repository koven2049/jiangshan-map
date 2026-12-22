"""Serialize releases and record a verified revision on the target host."""

from __future__ import annotations

import fcntl
import hashlib
import json
import os
import re
import shlex
import stat
import subprocess
import sys
import tempfile
from collections.abc import Mapping
from contextlib import ExitStack, contextmanager, suppress
from pathlib import Path

_GIT_SHA = re.compile(r"(?:[0-9a-fA-F]{40}|[0-9a-fA-F]{64})")
_FILE_SHA = re.compile(r"[0-9a-fA-F]{64}")
_REMOTE_TARGET = re.compile(
    r"(?P<host>[a-zA-Z0-9_][a-zA-Z0-9_.-]*@[a-zA-Z0-9][a-zA-Z0-9_.-]*):"
    r"(?P<path>.+)",
    re.DOTALL,
)
_OPEN_DIRECTORY = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
_OPEN_FILE = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK

# Send the target and backend over stdin so the login shell only runs a
# fixed command. The SSH session then holds one target-side lock open.
_REMOTE_PROGRAM = """\
import json
import sys

source, target = json.loads(sys.stdin.readline())
namespace = {"__name__": "_release_guard_remote"}
exec(compile(source, "<release_guard>", "exec"), namespace)
namespace["_serve"](target)
"""
_REMOTE_COMMAND = "python3 -I -c " + shlex.quote(_REMOTE_PROGRAM)


@contextmanager
def _directory(path, *, dir_fd=None):
    fd = os.open(path, _OPEN_DIRECTORY, dir_fd=dir_fd)
    try:
        yield fd
    finally:
        os.close(fd)


def _resolve_target(path, allow_missing):
    path = Path(path)
    if not path.is_absolute():
        path = Path.home() / path
    root = path.resolve(strict=False)
    if root == root.parent:
        raise RuntimeError(f"release target must be an existing non-root directory: {root}")
    if root.is_dir():
        return root
    if allow_missing and not path.is_symlink() and not root.exists() and root.parent.is_dir():
        return root
    raise RuntimeError(f"release target is not a directory: {root}")


def _read_revision(record):
    try:
        fd = os.open(record, _OPEN_FILE)
    except FileNotFoundError:
        return None
    with os.fdopen(fd, "rb") as stream:
        if not stat.S_ISREG(os.fstat(stream.fileno()).st_mode):
            raise RuntimeError(f"invalid release record: {record}")
        value = stream.read(66).decode("ascii", errors="replace").removesuffix("\n")
    if not _GIT_SHA.fullmatch(value):
        raise RuntimeError(f"invalid release revision: {record}")
    return value.lower()


def _file_digest(root, name):
    path = (root / name).resolve(strict=True)
    if not path.is_relative_to(root) or path == root:
        raise RuntimeError(f"verification path escapes target: {name!r}")

    # Walk the resolved path with no-follow directory handles so a symlink
    # substituted after resolve cannot redirect the read outside the target.
    with ExitStack() as stack:
        parent_fd = stack.enter_context(_directory(root))
        *parents, basename = path.relative_to(root).parts
        for part in parents:
            parent_fd = stack.enter_context(_directory(part, dir_fd=parent_fd))
        fd = os.open(basename, _OPEN_FILE, dir_fd=parent_fd)
        with os.fdopen(fd, "rb") as stream:
            if not stat.S_ISREG(os.fstat(stream.fileno()).st_mode):
                raise RuntimeError(f"verification path is not a regular file: {name!r}")
            digest = hashlib.sha256()
            for chunk in iter(lambda: stream.read(1024 * 1024), b""):
                digest.update(chunk)
    return digest.hexdigest()


def _verify(root, files):
    for name, expected in files.items():
        try:
            actual = _file_digest(root, name)
        except OSError as error:
            raise RuntimeError(f"cannot verify release file {name!r}: {error}") from error
        if actual != expected:
            raise RuntimeError(f"SHA-256 mismatch for release file {name!r}")


def _write_revision(record, revision):
    fd, temporary = tempfile.mkstemp(dir=record.parent, prefix=record.name + ".")
    try:
        with os.fdopen(fd, "w", encoding="ascii") as stream:
            stream.write(revision + "\n")
            stream.flush()
            os.fchmod(stream.fileno(), 0o644)
            os.fsync(stream.fileno())
        os.replace(temporary, record)
    finally:
        Path(temporary).unlink(missing_ok=True)


class _LockedTarget:
    def __init__(self, root, lock, lock_fd):
        self.root = root
        self.lock = lock
        self.lock_fd = lock_fd
        self.record = root.with_name(f".{root.name}.release-revision")
        self.previous = _read_revision(self.record)

    def check_lock(self):
        try:
            lock_stat = self.lock.lstat()
        except FileNotFoundError as error:
            raise RuntimeError(f"release lock directory disappeared: {self.lock}") from error
        if not os.path.samestat(os.fstat(self.lock_fd), lock_stat):
            raise RuntimeError(f"release lock directory was replaced: {self.lock}")

    def call(self, operation, payload):
        self.check_lock()
        if operation == "verify":
            _verify(self.root, payload)
        elif operation == "record":
            revision, files = payload
            _verify(self.root, files)
            self.check_lock()
            _write_revision(self.record, revision)
        else:
            raise ValueError(f"unknown release guard operation: {operation}")


@contextmanager
def _hold(path, allow_missing=False):
    with ExitStack() as stack:
        try:
            root = _resolve_target(path, allow_missing)
            lock = root.with_name(f".{root.name}.release-lock")
            lock.mkdir(mode=0o755, exist_ok=True)
            # Keep this inode stable so all publishers open the same lock.
            # Closing the descriptor releases it even after process death.
            lock_fd = stack.enter_context(_directory(lock))
            try:
                fcntl.flock(lock_fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError as error:
                raise RuntimeError(f"release target is locked: {lock}") from error
            endpoint = _LockedTarget(root, lock, lock_fd)
        except OSError as error:
            raise RuntimeError(str(error)) from error
        endpoint.check_lock()
        yield endpoint
        endpoint.check_lock()


def _reply(**reply):
    print(json.dumps(reply), flush=True)


def _serve(path):
    try:
        with _hold(path, allow_missing=True) as endpoint:
            _reply(result=endpoint.previous)
            for request in sys.stdin:
                try:
                    operation, payload = json.loads(request)
                    if operation == "close":
                        break
                    endpoint.call(operation, payload)
                except (OSError, RuntimeError, ValueError) as error:
                    _reply(error=str(error))
                else:
                    _reply(result=None)
            else:
                return
        _reply(result=None)
    except BrokenPipeError:
        return
    except (OSError, RuntimeError, ValueError) as error:
        _reply(error=str(error))


class _RemoteTarget:
    def __init__(self, process, stderr):
        self.process = process
        self.stderr = stderr

    def send(self, request):
        try:
            self.process.stdin.write(json.dumps(request) + "\n")
            self.process.stdin.flush()
        except OSError as error:
            raise RuntimeError(self.failure()) from error

    def failure(self):
        self.stderr.seek(0)
        detail = self.stderr.read().strip()
        return f"SSH release session failed: {detail or 'connection closed'}"

    def receive(self):
        line = self.process.stdout.readline()
        if not line:
            raise RuntimeError(self.failure())
        try:
            reply = json.loads(line)
            if "error" in reply:
                raise RuntimeError(reply["error"])
            return reply["result"]
        except (TypeError, KeyError, json.JSONDecodeError) as error:
            raise RuntimeError("invalid SSH release response") from error

    def call(self, operation, payload):
        self.send((operation, payload))
        self.receive()


@contextmanager
def _hold_remote(host, path):
    source = Path(__file__).read_text(encoding="utf-8")
    command = [
        "ssh",
        "-T",
        "-o",
        "BatchMode=yes",
        "-o",
        "ConnectTimeout=10",
        "-o",
        "ServerAliveInterval=10",
        "-o",
        "ServerAliveCountMax=2",
        "--",
        host,
        _REMOTE_COMMAND,
    ]
    with tempfile.TemporaryFile(mode="w+t", encoding="utf-8") as stderr:
        with subprocess.Popen(
            command,
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=stderr,
            text=True,
            encoding="utf-8",
        ) as process:
            endpoint = _RemoteTarget(process, stderr)
            try:
                endpoint.send((source, path))
                endpoint.previous = endpoint.receive()
                yield endpoint
                endpoint.call("close", None)
            finally:
                with suppress(BrokenPipeError):
                    process.stdin.close()
                try:
                    process.wait(timeout=35)
                except subprocess.TimeoutExpired as error:
                    process.kill()
                    raise RuntimeError("SSH release session did not close") from error
            if process.returncode:
                raise RuntimeError(endpoint.failure())


def _connect(target):
    target = os.fspath(target)
    if not isinstance(target, str) or "\x00" in target:
        raise ValueError("release target must be a path string")
    if Path(target).is_absolute():
        return _hold(target)
    remote = _REMOTE_TARGET.fullmatch(target)
    if remote is None:
        raise ValueError("expected an absolute path or user@host:path")
    path = remote["path"]
    if path.startswith("~/"):
        path = path[2:] or "."
    return _hold_remote(remote["host"], path)


def _verification_files(files):
    if not isinstance(files, Mapping) or not files:
        raise ValueError("verification requires a nonempty path-to-SHA-256 mapping")
    normalized = {}
    for name, digest in files.items():
        if not isinstance(name, str) or "\x00" in name:
            raise ValueError("verification paths must be project-relative strings")
        path = Path(name)
        if not path.parts or path.is_absolute() or ".." in path.parts:
            raise ValueError(f"invalid project-relative verification path: {name!r}")
        if not isinstance(digest, str) or not _FILE_SHA.fullmatch(digest):
            raise ValueError(f"invalid SHA-256 for release file {name!r}")
        normalized[str(path)] = digest.lower()
    return normalized


class ReleaseLease:
    """Verification and recording operations associated with a held lock."""

    def __init__(self, endpoint, revision):
        self.previous = endpoint.previous
        self._endpoint = endpoint
        self._revision = revision
        self._active = True
        self._verified = None

    def _call(self, operation, payload):
        if not self._active:
            raise RuntimeError("release lease has ended")
        try:
            self._endpoint.call(operation, payload)
        except OSError as error:
            raise RuntimeError(str(error)) from error

    def verify(self, files):
        """Check project-relative regular files against their SHA-256 digests."""
        self._verified = None
        files = _verification_files(files)
        self._call("verify", files)
        self._verified = files

    def record(self):
        """Recheck the verified files and atomically record this revision."""
        if self._verified is None:
            raise RuntimeError("verify the release files before recording a revision")
        self._call("record", (self._revision, self._verified))


@contextmanager
def guard(target, revision, *, rollback=False):
    """Hold the target's release lock and expose its last verified revision.

    Target is a local absolute path or ``user@host:path``. Relative remote
    paths resolve from the login account's home. Remote releases can create
    their target directory under an existing parent. The caller determines
    whether the revision can follow ``lease.previous``, including a rollback.
    """
    if not isinstance(revision, str) or not _GIT_SHA.fullmatch(revision):
        raise ValueError("release revision must be a full 40- or 64-digit Git SHA")
    if not isinstance(rollback, bool):
        raise ValueError("rollback must be a bool")

    with _connect(target) as endpoint:
        lease = ReleaseLease(endpoint, revision.lower())
        try:
            yield lease
        finally:
            lease._active = False
