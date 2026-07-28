#!/usr/bin/env python3
"""
내부 시험: exit_watcher.py
Runs as a sidecar with shareProcessNamespace=true.
Polls every 1ms for the inference process to exit, then prints [T1] ns timestamp.
"""
import subprocess
import time
import sys

POLL_INTERVAL = 0.001  # 1ms

def is_inference_running():
    r = subprocess.run(
        ["pgrep", "-f", "inference_script_v3"],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )
    return r.returncode == 0

# Wait until inference process appears (so we don't fire immediately)
while not is_inference_running():
    time.sleep(0.01)

# Now poll until it exits
while is_inference_running():
    time.sleep(POLL_INTERVAL)

# T1: process exited (nanoseconds)
print(f"[T1] {time.time_ns()}", flush=True)
sys.exit(0)
