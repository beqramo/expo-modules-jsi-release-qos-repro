#!/bin/sh
# Names the app+0x… frames of a report's stall captures with the dSYM of the build that wrote it.
# usage: scripts/symbolicate.sh <report.json> <path/to/App.app.dSYM>
set -eu
report=$1; dsym=$2
dwarf=$(ls "$dsym"/Contents/Resources/DWARF/* | head -1)
python3 - "$report" "$dwarf" <<'PY'
import json, subprocess, sys
report, dwarf = sys.argv[1], sys.argv[2]
d = json.load(open(report))
for phase in ("idle", "pressure"):
    for i, stall in enumerate(d.get(phase, {}).get("stalls", [])):
        print(f"== {phase} stall {i + 1}: main thread had waited {stall['mainWaitedMsAtCapture']:.1f} ms")
        for t in stall["threads"]:
            print(f"-- {t['role']} thread  qos={t['qos']}  state={t['runState']}  queue={t['queue'] or '-'}  name={t['name'] or '-'}")
            for f in t["frames"]:
                if f.startswith("app+"):
                    addr = hex(0x100000000 + int(f[4:], 16))
                    sym = subprocess.run(["atos", "-o", dwarf, "-arch", "arm64", "-l", "0x100000000", addr],
                                         capture_output=True, text=True).stdout.strip()
                    print(f"     {sym}")
                else:
                    print(f"     {f}")
PY
