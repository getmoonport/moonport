import os
import signal
import subprocess
import sys
import time

limit = int(sys.argv[1])
started = time.monotonic()
proc = subprocess.Popen(sys.argv[2:], start_new_session=True)

def stop(sig, _frame=None):
    print(f"stopping batch signal={sig} elapsed_s={time.monotonic() - started:.3f}", flush=True)
    try:
        os.killpg(proc.pid, signal.SIGTERM)
        proc.wait(timeout=5)
    except subprocess.TimeoutExpired:
        os.killpg(proc.pid, signal.SIGKILL)
        proc.wait()
    except ProcessLookupError:
        pass
    sys.exit(124 if sig == signal.SIGALRM else 128 + sig)

for sig in (signal.SIGHUP, signal.SIGINT, signal.SIGTERM):
    signal.signal(sig, stop)

try:
    rc = proc.wait(timeout=limit)
except subprocess.TimeoutExpired:
    stop(signal.SIGALRM)
print(f"batch_exit={rc} elapsed_s={time.monotonic() - started:.3f}", flush=True)
sys.exit(rc if rc >= 0 else 128 - rc)
