# What changed in the open Mac window

When the window was visible, an update to two speed labels could keep SwiftUI rendering for much of the next second. Version 0.1.1 uses fixed-width fields and a static material for the speed readout. It skips publishing equal formatted readings. Counters stay live and raw totals retain their precision. Opening the list no longer starts a batch latency check unless you enable it.

## Same-machine comparison

| Window implementation | Run 1 | Run 2 | Mean |
|---|---:|---:|---:|
| 0.1.0 at 461a5bf | 32.215% | 29.907% | 31.06% |
| 0.1.1 window changes | 1.494% | 1.425% | 1.46% |

Percent of one logical CPU core consumed by the test process. A change of 29.60 percentage points in this particular workload. Two short runs per version are insufficient to predict battery life, throughput, idle cost or performance on another Mac.

## Measurement protocol

- Apple M3 Pro, macOS 26.7.1. Swift 6 with optimizations and the DEBUG flag for an in-memory test vault.
- A nonactivating 940 × 700 panel hosts the app's SwiftUI content. Two synthetic groups of 98 servers each, simulated TUN status, changing download and upload rates once a second. No helper, live profiles, network probes, packet forwarding or production startup.
- Warm up for 3.5 seconds, then sample for 15 seconds. Count only runs with the panel visible on every tick, one sampler and all 15 speed changes. An initial calibration run with 14 changes was discarded before the four runs above.
- Divide the change in user plus system CPU time from getrusage(RUSAGE_SELF) by monotonic elapsed time. The test process excludes WindowServer and the separate VPN engine.
- The second build replaces TrafficMonitor, GlassModifiers, ContentView, ServerRow and SettingsView together. This experiment cannot isolate the contribution of any one change. The per-launch network wait is tested separately.

## Check your workload

Use a disposable test subscription. Compare the same Mac, window size, selected server and transfer workload. Keep live counters on, let background probes finish and use Activity Monitor to record Northwake, the helper, the core and WindowServer separately. Also check the window fully covered and the app hidden. Record the OS, chip, app version and visibility. Keep hostnames, credentials, IP addresses, profiles and raw logs private.

## Repeat the synthetic comparison

[The portable benchmark](Scripts/benchmark-window/README.md) compiles against two local checkouts. It substitutes offline services for the test vault and privileged helper. It uses the same dimensions, tick cadence and visibility rules as the original test. Its service stubs differ from the original DEBUG fixture, so record both new runs together when comparing results.

```sh
git worktree add --detach ../northwake-before v0.1.0
git worktree add --detach ../northwake-after v0.1.1
python3 -I Scripts/benchmark-window/run.py --source-root ../northwake-before --runs 3
python3 -I Scripts/benchmark-window/run.py --source-root ../northwake-after --runs 3
```
