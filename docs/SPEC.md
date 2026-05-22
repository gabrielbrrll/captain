# Binnacle — product spec

A precise definition of what Binnacle is and how it decides things, so behavior is intentional
rather than tuned to one machine.

## Identity

A menu-bar **advisor** for Mac resource health — not just a gauge. It explains what's wrong,
why, who's responsible, and what to do, in plain language, from the user's own data.

## What it measures (every `sampleIntervalSec`, default 4s)

| Signal | Source |
|---|---|
| Memory pressure | `kern.memorystatus_vm_pressure_level` (1 normal / 2 warning / 4 critical) |
| Memory free % | `vm_stat` (free+inactive+speculative+purgeable ÷ `hw.memsize`) — *informational* |
| Swap used / total | `sysctl vm.swapusage` — *informational* |
| Paging rate | `vm_stat` Pageouts delta — *informational* |
| CPU load | `getloadavg()`, normalized per core (`hw.ncpu`) |
| CPU busy % | sum of `ps %cpu` ÷ cores |
| Thermal | `pmset -g therm` CPU speed limit |
| Battery | `pmset -g batt` |
| Foreground app | `NSWorkspace.frontmostApplication` |
| Top processes | `ps -axro pid,rss,%cpu,comm`, grouped into apps |
| Crashes / hangs / jetsam | `~/Library/Logs/DiagnosticReports/*.ips` (scanned every 5 min) |

## How status is decided (RAM-size independent)

`status = worst of:`
- **memory**: OS pressure level → `1`=Steady, `2`=Watch, `4`=Pressure (the source of truth).
- **cpu**: per-core load ≥ `loadCritPerCore` (1.5) → Pressure; ≥ `loadWarnPerCore` (1.0) → Watch.
- **thermal**: CPU speed limit < `thermalWarn` (90%) → Watch.

There are deliberately **no absolute memory/swap thresholds** — those would be machine-specific.
Swap GB and free % are shown as supporting magnitude only.

## Events recorded

`MEM_PRESSURE` (severity from OS level), `CPU_SUSTAINED` (≥3 consecutive ticks over the
per-core threshold), `THERMAL_THROTTLE`, and from crash reports `CRASH` / `HANG` / `SPIN` /
`MEM_KILL` / etc. Each pressure event snapshots the top processes so culprits can be attributed.

## How advice is generated (from the user's own data)

- Top memory app over 2 GB → quit/restart suggestion (restart for many-process apps).
- Top CPU culprit (most frequent lead in CPU events) → "close it when idle".
- Low free disk, repeat-crashing app, Spotlight indexing (the only named system process).
No user application is hardcoded.

## Storage & privacy

Local SQLite at `~/.local/share/binnacle/binnacle.db` (WAL). No network, no root. Auto-prunes
after `retentionDays` (45). Weekly markdown digest in `~/.local/share/binnacle/digests/`.

## Install (login item)

Copy the release binary to a stable path (e.g. `~/.local/share/binnacle/bin/Binnacle`) and load
a launch agent (`com.binnacle.menubar`, `RunAtLoad` + `KeepAlive`). The binary shows a status
item directly; no `.app` bundle is required.

## Non-goals (v1)

- Taking actions automatically (it only advises; quitting is always user-confirmed).
- Sensors/fan control, GPU, network graphs (that's the territory of Stats / iStat Menus).
- Any cloud/telemetry.
