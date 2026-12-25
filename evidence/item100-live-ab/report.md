# Item 100 — first live A/B on Duo (Sifu, stock DD-Turnip vs freedreno-guest)

Branch: `mitchellkager/turnip-item100-driver-ab` (commits `bdf10be`, `a7ed650`).
Date: 2026-12-24. Workload: `bench/droiddeck/workloads/sifu-scene.sh` (Sifu 2138710, fixed scene, 60 s window, fresh session per run), `RUNS=1`.

## Result

**Arm A (stock DD-Turnip v1.9.0) — MEASURED: scene at 37.3 fps** (194 frames, 60 s window, 24 ms target cadence, 43.3 % off-cadence). Guest ICD proven in the session log: `vulkan driver: imported .../DD-Turnip_v1.9.0/...`.
Run dir: `bench/droiddeck/results/sifu-scene-20261224-145447/out/r1_a/` (`extra.jsonl`, `session-icd.log/`).

**Arm B (freedreno-guest / Turnip-Duo v9.9 glibc) — NOT MEASURABLE: guest segfaults at session start.**
Repeated attempts (5/5 pre-compaction + the 14:54 bench `r1_b`) all end with the guest dying before Sifu's UI: launcher record `GUEST_EXIT … status 139` (SIGSEGV), `wl_reset: steam start failed`. The driver *switch itself works* (prefs flip → new session → `linuxDriver=freedreno-guest`, ICD import line present in the failed session's log); the crash is a **driver-side bug in the freedreno-guest build, not a harness or switch problem**. Nothing to benchmark until that build boots the guest.

## Switch mechanics and per-run cost (item 1198 question)

- The switch is a **prefs file flip** (`com.droiddeck.launcher` pref `linuxDriver`): programmatic, **< 1 s**, no UI taps. Both driver zips are pre-imported into `files/linux_vulkan_drivers/`, so switching is selection, not install.
- **A guest/session restart is still required**: the pref is read at session start. That restart — plus Sifu's boot+load — is the real per-run cost, **not** the switch. Observed: 14:54 A run reached a live scene on an already-booted session (gate passed first shot); the 15:39 fresh-boot A run was still on Sifu's `LOADING` screen after the 10-min gate budget (see open issues).
- Before (manual): SAF-picker import via UI + confirm taps, minutes of operator time, failure-prone (the harness's `dd_import` calls at 14:54 hit invalid `ddctl` verb forms and only "worked" because prefs were already pre-set). After: scripted prefs flip + session restart, fully unattended.

## Device state (owner requirement: restore stock)

Prefs verified on disk at end of work: `linuxDriver=DD-Turnip_v1.9.0` (stock). The 15:39 dry-run never left the A arm, so prefs were untouched by it. **Caveat: the Duo went offline ~15:52** (Tailscale-unreachable from both this host and homelab — power/sleep, not a tunnel issue) during/right after that run; re-verify `linuxDriver` on next power-on. No sessions were left running by this worker.

## Open issues

1. **B driver crash (blocks the A/B comparison)** — guest SIGSEGV at session start under freedreno-guest v9.9-glibc. Needs the driver-side worker; the launcher/guest log bundle for a crashed session is the next evidence to pull.
2. **Sifu fresh-boot load hang** — 15:39 run: fresh session hung on `LOADING` > 10 min (screenshot in `sifu-scene-20261224-153909/out/r1_a/screenshot.png`); same scene reached fine the afternoon. One-off vs. post-B-crash guest state: unknown, retest when device is back.
3. **Harness** — fixed in `bdf10be` + `a7ed650`: (a) sampler `local` at subshell top level killed it; (b) `dd_arm_log_check` tested the log *directory* with `-f` → every gate false-failed; (c) invalid `ddctl` verbs masked by `|| true`; (d) sampler loop died on the first transient adb failure under `set -euo pipefail`. The 14:54 A numbers above are valid (scene provably live) despite (a)–(c); a clean re-run (samples + gate + B behavior) needs the device back.

## 2026-12-24 (evening): bench title changed — Sifu off the critical path

Owner decision (via coordinator): Sifu (2138710, 32.5GB) is dropped from the
follow-up pass; the owner installed two lighter titles on the re-provisioned
Duo, and the harness now runs those:

- **Art of Rally (Steam 550320)** — primary bench title
- **BALL X PIT (Steam 2062430)** — fallback if the primary fails to launch

Both app IDs verified against the official Steam store API (2026-12-24).

Harness changes: new game-agnostic workload `bench/droiddeck/workloads/light-scene.sh`
(same fresh-session arm switch, same ICD-proof gate + non-static-scene
screenshot gate, same 60 s window / GPU sampler / SF / pacing / gfxinfo
capture; records `game_app_id` per run in `extra.jsonl` + `metrics.csv`).
`run-item100-followup.sh` and `run-sifu-ab.sh` (default) now use it;
`workloads/sifu-scene.sh` is kept for the later heavy-title pass.

**Scope note for the numbers:** these lighter titles give a fast-iteration
A/B of the two driver arms, NOT the definitive Sifu perf comparison. The
14:54 / 15:39 Sifu rows above remain Sifu-only history; Sifu can still be
re-downloaded later if the owner wants the heavy-title numbers.
