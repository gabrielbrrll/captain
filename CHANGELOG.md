# Changelog

All notable changes to Binnacle are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/) and the project
adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [0.2.0] — 2026-05-24

### Added
- **Weekly digest, auto-generated.** Every 7 days Binnacle writes a markdown
  report to `~/.local/share/binnacle/digests/YYYY-Www.md` and posts a clickable
  notification with the top idle apps as preview. The first digest fires 7 days
  after install (not on empty data).
- **"Do this now" action block** at the top of every digest. Top 4 ranked
  recommendations with quantified impact, de-duped: pressure-event culprits,
  largest idle hoarders, autostart hoarders to disable from Login Items, and
  frequent crashers to reinstall.
- **Idle-hoarder detection.** Apps that hold ≥ 200 MB of memory without ever
  coming to the foreground in the window. Surfaced in the menu (with combined
  GB total) and as a dedicated digest section.
- **Autostart-hoarder detection.** Stricter signal — apps present in ≥ 50% of
  sample timestamps but never used — for "remove from Login Items" suggestions.
- **Week-over-week trend deltas** in the digest summary (`▲ +12m vs prev`,
  `▼ -34m vs prev`, `— flat vs prev`) for every pressure kind.
- **Dynamic app-name resolution** via `NSRunningApplication`. Helper subprocesses
  resolve via parent-PID lookup (`sysctl KERN_PROC_PID`). Cached per process
  name, refreshed on every sample. No vendor curation required.

### Changed
- **Quit action uses `NSRunningApplication.terminate()`** instead of osascript.
  Apps now receive a proper Cmd-Q equivalent (save-prompts, normal teardown);
  raw `kill SIGTERM` is only used as a fallback for non-app processes.
- **`APP_MAP` shrunk from ~80 vendor-specific entries to 3** (CLI tools and the
  Android emulator). Everything else resolves dynamically at runtime.

### Fixed
- **Recurring SIGSEGV in `sqlite3VdbeExec`.** The Store held a single `sqlite3*`
  shared between the main thread and `HangWatch.scan` on a utility queue with
  no synchronization, corrupting VDBE state. Every public `Store` method now
  runs inside a private serial `DispatchQueue`.
- **Possible NULL deref in `trouble`, `crashes`, `heaviestAvg`.** A row with a
  NULL text column would crash inside `String(cString:)`. New `text(_:_:)`
  helper returns `""` on NULL.

### Performance
- **Menubar lag eliminated.** Every menu rebuild was running a 200k-row
  `GROUP BY name` over `proc_samples` on the main thread, every 4 seconds.
  `AppDelegate` now caches trouble / crashes / idle hoarders / tips on a
  background utility queue (refreshed every 60 s); `buildMenu` does zero
  DB work. First click after launch is instant; subsequent menu rebuilds
  cost only menu-item allocation.

## [0.1.0] — initial release

Initial menu-bar resource advisor: per-sample memory / swap / CPU / power
gauges, heaviest-process attribution, pressure-event detection, crash/hang
tracking from `~/Library/Logs/DiagnosticReports`, and an on-demand markdown
digest.

[Unreleased]: https://github.com/gabrielbrrll/binnacle/compare/v0.2.0...HEAD
[0.2.0]: https://github.com/gabrielbrrll/binnacle/compare/v0.1.0...v0.2.0
[0.1.0]: https://github.com/gabrielbrrll/binnacle/releases/tag/v0.1.0
