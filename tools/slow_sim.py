#!/usr/bin/env python3
"""Run a command with the simulator under load like GitHub's runner (docs/TESTING.md, "Under load like GitHub's").

GitHub's macOS runner is a virtual machine on shared hardware: the whole simulator stops for a moment, then carries on, so a tap can reach the app seconds
after it was sent and the screen can change in between (2026-12-05 and 06). Loading the Mac with other work does not do that: macOS keeps the simulator
responsive. This pauses every process of the booted simulator (all of it, as a paused machine would) for a random moment, again and again, and runs those
processes on the efficiency cores, while the command runs; at the end everything is resumed.

    tools/slow_sim.py [--udid UDID] [--max-pause 2.0] [--seed N] -- tools/run_e2e.sh -destination id=UDID -only-testing:...
"""
from __future__ import annotations

import argparse
import json
import os
import random
import signal
import subprocess
import sys
import threading
import time


def descendants(table: list[tuple[int, int]], root: int) -> set[int]:
    """Every process under `root` (and root itself), from (pid, parent pid) pairs."""
    children: dict[int, list[int]] = {}
    for pid, ppid in table:
        children.setdefault(ppid, []).append(pid)
    found, todo = set(), [root]
    while todo:
        pid = todo.pop()
        if pid not in found:
            found.add(pid)
            todo.extend(children.get(pid, []))
    return found


def schedule(rng: random.Random, max_pause: float) -> tuple[float, float]:
    """One cycle: how long the simulator runs, then how long it stops. Most pauses are short and some are long, as on GitHub (a run of 0.2 to 1.5 s,
    a pause up to max_pause, a third of them under a tenth of it)."""
    run = rng.uniform(0.2, 1.5)
    pause = rng.uniform(0.05, max_pause) if rng.random() > 1 / 3 else rng.uniform(0.02, max_pause / 10)
    return run, pause


def booted_udid() -> str:
    devices = json.loads(subprocess.check_output(["xcrun", "simctl", "list", "devices", "booted", "-j"]))["devices"]
    booted = [d["udid"] for runtime in devices.values() for d in runtime if d.get("state") == "Booted"]
    if len(booted) != 1:
        sys.exit(f"slow_sim: {len(booted)} simulators are booted; name one with --udid")
    return booted[0]


def simulator_pids(udid: str) -> set[int]:
    roots = subprocess.run(["pgrep", "-f", f"launchd_sim.*{udid}"], capture_output=True, text=True, check=False).stdout.split()
    if not roots:
        return set()
    rows = subprocess.check_output(["ps", "-axo", "pid=,ppid="], text=True).split("\n")
    table = [(int(a), int(b)) for a, b in (r.split() for r in rows if r.strip())]
    return descendants(table, int(roots[0]))


def signal_all(pids: set[int], sig: int) -> None:
    for pid in pids:
        try:
            os.kill(pid, sig)
        except (ProcessLookupError, PermissionError):
            pass


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--udid", help="the simulator (default: the one booted)")
    parser.add_argument("--max-pause", type=float, default=2.0, help="longest pause in seconds (GitHub's reach about 2, taps arrived 9 s late)")
    parser.add_argument("--seed", type=int, help="repeat a run's pauses")
    parser.add_argument("command", nargs=argparse.REMAINDER)
    args = parser.parse_args()
    command = args.command[1:] if args.command[:1] == ["--"] else args.command
    if not command:
        parser.error("give the command to run after --")
    udid = args.udid or booted_udid()
    seed = args.seed if args.seed is not None else random.randrange(1_000_000)
    print(f"slow_sim: simulator {udid}, pauses up to {args.max_pause} s, seed {seed}", flush=True)
    rng = random.Random(seed)
    stop = threading.Event()
    slowed: set[int] = set()
    paused: set[int] = set()

    def load() -> None:
        while not stop.is_set():
            run, pause = schedule(rng, args.max_pause)
            if stop.wait(run):
                break
            pids = simulator_pids(udid)
            for pid in pids - slowed:
                subprocess.run(["taskpolicy", "-b", "-p", str(pid)], capture_output=True, check=False)
            slowed.update(pids)
            paused.clear()
            paused.update(pids)
            signal_all(pids, signal.SIGSTOP)
            time.sleep(pause)
            signal_all(pids, signal.SIGCONT)
            paused.clear()

    worker = threading.Thread(target=load, daemon=True)
    worker.start()
    try:
        return subprocess.call(command)
    finally:
        stop.set()
        worker.join(timeout=args.max_pause + 5)
        signal_all(paused | simulator_pids(udid), signal.SIGCONT)
        for pid in simulator_pids(udid):
            subprocess.run(["taskpolicy", "-B", "-p", str(pid)], capture_output=True, check=False)


if __name__ == "__main__":
    sys.exit(main())
