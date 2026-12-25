# Item 100 light-title A/B pass — TERMINATED-BY-OWNER (2026-12-24)

Per owner stop-order (relayed 2026-12-24 ~23:39 local): terminate all test attempts, restore
clean baseline, do not start Arm B.

## State at stop
- The re-pointed light-title pass (Art of Rally 550320 / BALL X PIT 2062430) had NOT started:
  it was holding for the device-free signal. No item-100 runs exist under
  bench/droiddeck/results/ for the light workload.
- At the moment of the stop order the device had a live Steam session (phase READY,
  focusedApp 550320, firstFrame=true) from the item-102 shared-window Arm A (stock driver).

## Actions taken
1. `ddctl stop` executed successfully -> session phase IDLE, running=false,
   failure=null, artifactsComplete=true (run data flushed to device log dir
   /data/user/0/com.droiddeck.launcher/files/logs/2026-12-24-13-steam/ before stop).
2. Driver state verified via `ddctl prefs get session`: linuxDriver="" (no override),
   gpuAutoInstalled=["DD-Turnip_v1.9.0"], gpuDriverMode="mix" -> active driver is the
   stock DD-Turnip v1.9.0 default; no pending switch.
3. No host-side builds in flight (all item-100 background tasks completed; no MESA_REF
   build started by this worker). Nothing to abandon or import.

## Device afterwards
Immediately after the stop the Duo stopped answering ADB (port 5555 closed; Tailscale IP
100.101.9.107 dark on all probed ports) — consistent with the owner taking the device over.
IDLE was confirmed at stop time; the post-termination unreachability is outside this pass.

## Partial data
- Item-100 results dir: unchanged (last recorded pass = sifu follow-up 2026-12-24-153909).
- The stopped in-flight run's data is the item-102 worker's (their /tmp/item102/armA/ +
  the device session log above); kept as-is, not cleaned up.

Status: TERMINATED-BY-OWNER (not failed). Device returned to: game IDLE + stock
DD-Turnip v1.9.0 active, no pending switch.
