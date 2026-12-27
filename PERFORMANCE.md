# What changed in the open Mac window

When the window was visible, an update to two speed labels could keep SwiftUI rendering for much of the next second. Version 0.1.1 uses fixed-width fields and a static material for the speed readout. It skips publishing equal formatted readings. Counters stay live and raw totals retain their precision. Opening the list no longer starts a batch latency check unless you enable it.

## Comparing 0.1.0 and 0.1.4

We ran each version four times on the same Apple M3 Pro running macOS 26.7.1. Each cell shows the test process’s average use of one logical CPU during a 15-second run. The rightmost column is the median across runs.

| macOS sources | Run 1 | Run 2 | Run 3 | Run 4 | Median |
|---|---:|---:|---:|---:|---:|
| [0.1.0](https://github.com/eg5or/northwake-macos/tree/v0.1.0) | 33.597% | 33.448% | 33.584% | 34.028% | **33.59%** |
| [0.1.4](https://github.com/eg5or/northwake-macos/tree/v0.1.4) | 1.889% | 1.883% | 1.818% | 1.859% | **1.87%** |

[View all eight samples and 120 one-second intervals](Scripts/benchmark-window/0.1.0-vs-0.1.4.json). The baseline is 0.1.0 at `461a5bf` and the candidate is 0.1.4 at `853aee3`. We built both from source with the same optimized Swift 6 offline harness, then alternated the order of each pair. The two versions ran in the order A B B A A B B A.

The 940 × 700 panel showed the actual SwiftUI view with 196 synthetic servers in two groups. We simulated an active TUN connection with changing speed labels and let each panel warm up for 3.5 seconds. All eight runs passed 15 visibility checks, received 15 updates and used a single sampler. The harness divides the process’s total user and system CPU time by elapsed wall time. It excludes WindowServer, the helper, VPN engine and real network traffic. These numbers tell us about the cost of the open window on this Mac. They cannot establish battery savings, tunnel throughput or total system CPU use.

## Repeat the comparison

Use the [benchmark runner](Scripts/benchmark-window/README.md) from the current main branch in a trusted clone with both tags. Keep the screen unlocked and the panel visible. The test uses temporary offline services, does not install either app and needs no live subscription.

```sh
git worktree add --detach ../northwake-before v0.1.0
git worktree add --detach ../northwake-after v0.1.4
python3 -I Scripts/benchmark-window/run.py --baseline-root ../northwake-before --source-root ../northwake-after --runs 4 --report window.json
```

## Check your workload

Use a disposable test subscription. Compare the same Mac, window size, selected server and transfer workload. Keep live counters on, let background probes finish and use Activity Monitor to record Northwake, the helper, the core and WindowServer separately. Also check the window fully covered and the app hidden. Record the OS, chip, app version and visibility. Keep hostnames, credentials, IP addresses, profiles and raw logs private.

## Earlier 0.1.1 experiment

The initial experiment used a different DEBUG fixture, different service stubs and two runs per version. Compare numbers only within each table. The two experiments cannot establish whether the window became faster or slower between 0.1.1 and 0.1.4.

| Window implementation | Run 1 | Run 2 | Mean |
|---|---:|---:|---:|
| 0.1.0 at 461a5bf | 32.215% | 29.907% | 31.06% |
| 0.1.1 window changes | 1.494% | 1.425% | 1.46% |

Percent of one logical CPU core consumed by the test process. A change of 29.60 percentage points in this particular workload. Two short runs per version are insufficient to predict battery life, throughput, idle cost or performance on another Mac.

### Original protocol

- Apple M3 Pro, macOS 26.7.1. Swift 6 with optimizations and the DEBUG flag for an in-memory test vault.
- A nonactivating 940 × 700 panel hosts the app's SwiftUI content. Two synthetic groups of 98 servers each, simulated TUN status, changing download and upload rates once a second. No helper, live profiles, network probes, packet forwarding or production startup.
- Warm up for 3.5 seconds, then sample for 15 seconds. Count only runs with the panel visible on every tick, one sampler and all 15 speed changes. An initial calibration run with 14 changes was discarded before the four runs above.
- Divide the change in user plus system CPU time from getrusage(RUSAGE_SELF) by monotonic elapsed time. The test process excludes WindowServer and the separate VPN engine.
- The second build replaces TrafficMonitor, GlassModifiers, ContentView, ServerRow and SettingsView together. This experiment cannot isolate the contribution of any one change. The per-launch network wait is tested separately.
