#!/usr/bin/env python3
"""Summarize Retrace launch traces from ~/Library/Logs/Retrace/launch.

Usage: scripts/summarize_launch_traces.py [--all] [--postboot] [N]
  N          number of most recent traces to show (default 3)
  --postboot only traces where the Mac had booted <15 min before launch
"""
import glob, json, os, sys

args = sys.argv[1:]
postboot = "--postboot" in args
count = next((int(a) for a in args if a.isdigit()), 3)
files = sorted(glob.glob(os.path.expanduser("~/Library/Logs/Retrace/launch/launch-*.json")))
if postboot:
    files = [f for f in files if f.endswith("-postboot.json")]
for path in files[-count:]:
    t = json.load(open(path))
    c = t["context"]
    print(f"\n=== {os.path.basename(path)}  v{t['appVersion']}")
    print(f"postBoot={c['isPostBootLaunch']} sinceBoot={c['secondsSinceBootAtLaunch']:.0f}s "
          f"parent={c['parentName']} service={c['launchServiceName']} "
          f"thermal={c['thermalStateAtLaunch']} battery={c['onBattery']} "
          f"complete={t['observationComplete']}")
    ready = t.get("readyMs")
    print(f"preMain={t['preMainMs']:.0f}ms ready={'%.0fms' % ready if ready else 'never'} "
          f"({t.get('readyReason')})")
    print("\nSlowest phases (ms since previous mark):")
    for m in sorted(t["marks"], key=lambda m: -m["sincePreviousMs"])[:10]:
        where = "MAIN" if m["onMainThread"] else "bg  "
        print(f"  {m['sincePreviousMs']:8.0f}  {where}  {m['phase']}  (t={m['tMs']:.0f})")
    if t["mainThreadStalls"]:
        print("\nMain-thread stalls (>150ms):")
        for s in sorted(t["mainThreadStalls"], key=lambda s: -s["durationMs"])[:10]:
            print(f"  {s['durationMs']:8.0f}ms at t={s['startMs']:.0f}  during {s['during']}")
    print("\nMachine snapshots:")
    for s in t["snapshots"]:
        top = "; ".join(s["busiestProcesses"][:3])
        print(f"  t={s['tMs']/1000:5.0f}s load={s['load1']:.1f} free={s['freeMemoryMB']:.0f}MB "
              f"pressure={s['memoryPressureLevel']} self={s['ownFootprintMB']:.0f}MB "
              f"cpu={s['ownCPUSeconds']:.1f}s | {top}")
