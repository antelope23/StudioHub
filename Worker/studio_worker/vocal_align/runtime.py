"""CPU memory and subprocess guards shared by alignment and rendering."""

import signal
import subprocess
import time
from contextlib import contextmanager, suppress
from contextvars import ContextVar
from functools import partial

from ..release3.runtime import StageMemory
from .warp import AlignmentError


_check_memory = ContextVar("alignment_memory_check", default=None)


@contextmanager
def memory_scope(*, peer_pid=None):
    if _check_memory.get() is not None:
        yield
        return
    memory = StageMemory(AlignmentError)
    token = _check_memory.set(partial(memory.check, peer_pid=peer_pid))
    try:
        yield
    finally:
        _check_memory.reset(token)


def check_memory(*, force=False):
    check = _check_memory.get()
    if check is None:
        check = StageMemory(AlignmentError).check
    check(force=force)


def run_child(command, check_cancelled, *, env=None, pass_fds=(), stdout=2, stderr=None) -> int:
    """Keep the child in the Worker process group and stdout off the NDJSON wire."""
    check_cancelled()
    memory = StageMemory(AlignmentError)
    memory.check(force=True)
    with subprocess.Popen(command, stdin=subprocess.DEVNULL, stdout=stdout, stderr=stderr,
                          env=env, pass_fds=pass_fds) as child:
        try:
            while True:
                check_cancelled()
                status = child.poll()
                if status is not None:
                    memory.check(force=True)
                    return status
                memory.check(force=True, peer_pid=child.pid)
                time.sleep(0.025)
        except BaseException:
            if child.returncode is None:
                with suppress(ProcessLookupError):
                    child.terminate()
                    child.send_signal(signal.SIGCONT)
                try:
                    child.wait(timeout=2)
                except subprocess.TimeoutExpired:
                    child.kill()
                    child.wait()
            raise
