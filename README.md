# ConcordBar

Ultralight native macOS menu bar companion for FlClash's standalone Rust core (`FlClashCore run` / `concord run`).

## Benchmark (Apple Silicon macOS)

Measured with macOS `footprint` and `top`:

| Setup | Resident Processes | Footprint | Peak | Threads | Graphics / IOSurface |
| :--- | :--- | :---: | :---: | :---: | :--- |
| **FlClash (window closed to menu bar)** | `FlClash` + `FlClashCore` | 275–280 MB | 533 MB | 71 | 82 MB graphics + 23 MB `IOSurface` |
| **Surge Mac** | `Surge` | 80 MB | 111 MB | 9 | 416 KB `IOSurface` |
| **ConcordBar + `FlClashCore run`** | `ConcordBar` (13 MB) + `FlClashCore` (13 MB) | **27 MB** | **28 MB** | **26** | **0 B** |

## Architecture

Instead of keeping the Flutter UI resident in the background:

- **ConcordBar** (AppKit `NSStatusItem`, `LSUIElement = true`, zero background timers/polling, `.ephemeral` `URLSession`) stays resident in the menu bar.
- **FlClashCore** runs independently via `concord run` with `--memory-watchdog` and `--memory-limit 128 MiB`, exposing `external-controller` only on `127.0.0.1:9097` with a random 24-byte secret (`0600` permissions on `~/.config/concord-bar/config.yaml`).
- **On-demand refresh**: status, mode, proxy groups, connections, and exact `ri_phys_footprint` are queried only when the menu opens.
- **Sandboxed rule providers**: `concord run` rejects provider paths outside `-d`, so external provider files are relocated into `~/.config/concord-bar/providers/` as relative paths (`./providers/<file>`) on sync.
- **Config optimizations applied on sync** (leaving FlClash's own files untouched):
  - `find-process-mode: off`
  - `geo-auto-update: false`
  - `profile.store-selected: true`
  - `dns.cache-max-size: 1024`
  - `log-level: warning`
- **Safe system proxy toggle**: detects the active default-route network service dynamically, saves its previous proxy settings, and restores them when disabled or when quitting.

## Usage

```bash
./build.sh
open build/ConcordBar.app
```

Optional Login Item (`launchd`):

```bash
./install-launchagent.sh
./uninstall-launchagent.sh
```

## Notes

- Requires FlClash installed at `/Applications/FlClash.app` (reuses `Contents/MacOS/FlClashCore`).
- Runtime configs, secrets, provider caches, and logs stay strictly in `~/.config/concord-bar/` and are never committed.
