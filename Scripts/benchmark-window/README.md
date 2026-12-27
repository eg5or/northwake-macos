# Northwake window CPU benchmark

Measure how much CPU the macOS window uses while a synthetic connection is active and both speed labels change every second. The panel floats above other windows for about 19 seconds and ignores clicks. Keep it visible and stay on the same desktop until it closes.

## Run

Use a regular logged-in macOS desktop account, macOS 14 or newer, a Swift 6 Xcode toolchain compatible with this checkout, Python 3.9 or newer and the system `sandbox-exec` tool. The benchmark exits if the sandbox cannot be applied. No VPN subscription, app installation, signing identity, Rust binary or administrator access is required.

From a trusted Northwake macOS checkout, run one sample with the following command.

```sh
python3 -I Scripts/benchmark-window/run.py
```

For a comparison, use the same runner for both local checkouts. Point `--source-root` at each checkout containing `Sources/Veil`. The older checkout can predate the benchmark itself.

```sh
python3 -I Scripts/benchmark-window/run.py --source-root ../before --runs 3
python3 -I Scripts/benchmark-window/run.py --source-root ../after --runs 3
```

Each command compiles once, waits five seconds and runs one to five sequential samples. End other builds before measuring. Keep hardware, display scale and refresh rate, accessibility options, power mode and foreground workload consistent. For longer comparisons alternate the order of the checkouts. Record the revisions, toolchain, hardware, sample count, individual results and median. Use only samples marked `valid=true`.

## Measurement

- The optimized Swift 6 test target hosts the real SwiftUI `ContentView` in a 940 × 700 point nonactivating AppKit panel. It uses Russian localization and a stable list of two synthetic subscriptions with 98 nodes each. The second node appears connected in TUN mode. Latencies are fixed.
- The synthetic source calls `TrafficMonitor.apply` on absolute one-second deadlines. After about 3.5 seconds of warmup, the fixture measures 15 seconds with `ContinuousClock`.
- `meanCPU` equals 100 times the change in user plus system CPU seconds from `getrusage(RUSAGE_SELF)`, divided by elapsed seconds. 100% corresponds to one logical CPU. `perSecond` gives the same calculation for individual intervals.
- A valid result requires 15 visible-window checks, 15 updates, one sampler loop, unchanged node IDs, simulated TUN without a live control client, and an elapsed interval of 14.95 to 15.25 seconds. Visibility is sampled once per second. It does not guarantee every pixel was unobscured.
- The test process exits automatically after measurement and has a 32-second internal watchdog. The runner limits each process to 40 seconds and the main Swift build to ten minutes. An invalid sample or failed command stops the run and returns a nonzero exit status.

This isolates the window and its UI work. It excludes packet forwarding, real network probes, a live tunnel, background reconnection and the production app delegate. CPU time spent by WindowServer or a separate process is outside the measurement. The result cannot establish battery savings, total VPN cost or throughput.

## Isolation and maintenance

The runner generates a temporary, ad hoc signed app with a unique bundle identifier and temporary home and data directories. It builds from local Swift sources and copies only a localization resource. It does not edit the checkout. The Python standard library removes the temporary directory on normal exit.

The production entry point, Keychain implementation and privileged helper client are excluded. Test-only Swift extensions seed connection state and latency values without connecting. The store discards saves. The runner removes the opening probe and helper checks from a generated copy of `ContentView.swift` and substitutes the synthetic traffic task. The panel ignores input and never runs the ordinary app startup path. The sandbox blocks networking, child processes, access to the production helper and writes outside the temporary workspace except for the null device.

Use only source trees you trust. The compiler runs before the panel sandbox starts. If startup code changes, review the overlay and offline assumptions before updating the runner. An unexpected task structure stops the build. Do not start the generated app directly.
