# MacStats

A local dashboard for this Mac's live hardware stats: CPU (per core, P/E), GPU,
memory, CPU/GPU/SSD/battery temperatures, fan speeds, system power, battery,
disk and network I/O, and top processes. No root, no pip installs.

## Run

Double-click `MacStats.command` in Finder: it starts the server and opens the
dashboard in your default browser. Close the Terminal window to stop it.

Or from a terminal:

```bash
python3 server.py
```

Then open http://127.0.0.1:8765. Options: `--port`, `--host`, `--interval` (seconds).

The first run compiles the native helper `bin/macstats-probe` from `probe/probe.m`
with `clang` (Xcode Command Line Tools). It is rebuilt automatically when the source changes.

## How it works

- `probe/probe.m`: Objective-C helper that reads the SMC (temperatures, fans, power),
  IOKit (GPU utilization, battery, disk I/O), Mach (CPU, memory) and sysctl (network),
  and prints one JSON line per sample.
- `server.py`: runs the probe, keeps 5 minutes of history, and serves the
  dashboard plus `/api/stats` and `/api/history`.
- `static/`: the dashboard (plain HTML/CSS/JS, SVG charts, light and dark themes).

Temperatures show the hottest sensor in each group. SMC key names are undocumented
and vary by chip; `bin/macstats-probe --keys` dumps every readable key if a value looks wrong.

## Credits

The SMC data layout and command numbers in `probe/probe.m` follow the interface
documented by community projects, notably
[smcFanControl](https://github.com/hholtmann/smcFanControl).
