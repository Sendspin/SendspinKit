#!/bin/bash
set -o pipefail
command -v timeout > /dev/null 2>&1 || { echo "requires GNU timeout: brew install coreutils"; exit 2; }
command -v python3 > /dev/null 2>&1 || { echo "requires python3"; exit 2; }

# exec delivers direct INT/TERM to the supervisor, not a shell waiting for it.
exec python3 - <<'PY'
import os
from pathlib import Path
import signal
import subprocess
import tempfile
import time

cancelled = 0


def cancel(signum, _frame):
    global cancelled
    cancelled = signum


signal.signal(signal.SIGINT, cancel)
signal.signal(signal.SIGTERM, cancel)
# waitid(WNOWAIT) must retain the child even after it exits.
signal.signal(signal.SIGCHLD, signal.SIG_DFL)
log_dir = Path(tempfile.mkdtemp(prefix="sendspin-origin-correlated."))
print(f"logs={log_dir}", flush=True)


def signal_group(child, signum):
    try:
        os.killpg(child.pid, signum)
    except ProcessLookupError:
        pass
    except PermissionError:
        # Darwin reports EPERM for a group with only an unreaped zombie.
        if not os.waitid(os.P_PID, child.pid, os.WEXITED | os.WNOHANG | os.WNOWAIT):
            raise


for iteration in range(1, 11):
    if cancelled:
        raise SystemExit(128 + cancelled)
    log = log_dir / f"strict-{iteration}.log"
    with log.open("wb") as output:
        child = subprocess.Popen(
            ["timeout", "-k", "3", "12", "swift", "test", "--skip-build",
             "--filter", "ClientAdvertiserOriginProbeTests"],
            env=dict(os.environ, LIBDISPATCH_COOPERATIVE_POOL_STRICT="1"),
            stdout=output, stderr=subprocess.STDOUT, start_new_session=True,
        )
        try:
            while not cancelled:
                if os.waitid(os.P_PID, child.pid, os.WEXITED | os.WNOHANG | os.WNOWAIT):
                    break
                time.sleep(0.02)
            # No poll/wait precedes these signals: the unreaped session leader
            # reserves its PID/PGID even if timeout has already exited. Popen's
            # session setup completes before it returns, including cancellation.
            signal_group(child, signal.SIGTERM)
            if cancelled:
                deadline = time.monotonic() + 3
                while time.monotonic() < deadline:
                    time.sleep(0.02)
        finally:
            # Descendants receive KILL before releasing the leader's numeric ID.
            # Nothing signals this group after wait reaps the owned child.
            signal_group(child, signal.SIGKILL)
            result = child.wait()
    if cancelled:
        raise SystemExit(128 + cancelled)
    if result < 0:
        result = 128 - result
    print(f"iteration={iteration} exit={result} log={log}", flush=True)
    if result:
        raise SystemExit(result)
PY
