# Northwake window CPU benchmark

Measure how much CPU the macOS window uses while a synthetic connection is active and both speed labels change every second. The panel floats above other windows for about 19 seconds and ignores clicks. Keep it visible and stay on the same desktop until it closes.

## Check the build without opening a window

Use macOS 14 or newer, Python 3.9 or newer and a Swift 6 Xcode toolchain compatible with the checkout. Run as a regular user. No VPN subscription, app installation, signing identity, Rust binary or administrator access is required.

From a trusted Northwake macOS checkout, check that the offline overlay still applies and builds.

```sh
python3 -I Scripts/benchmark-window/run.py --build-only
```

This compiles the same optimized fixture, applies an ad hoc signature and verifies it. The temporary app is removed without launching it. This mode works without a desktop session or `sandbox-exec`. It produces no CPU samples and does not check runtime sandbox behavior. Use `--source-root ../before` to check a different local source tree, including v0.1.0. Choose either `--build-only` or `--runs`.

## Measure CPU

Measurement requires a logged-in macOS desktop and the system `sandbox-exec` tool. The benchmark exits if it cannot apply the sandbox. To collect one sample, run the following command.

```sh
python3 -I Scripts/benchmark-window/run.py
```

## Compare two revisions

Use the runner from a checkout that supports both revisions. The older directory can predate the benchmark itself. In this example the current checkout provides the candidate and the other checkout provides the baseline.

```sh
python3 -I Scripts/benchmark-window/run.py --baseline-root ../before --runs 4 --report window.json
```

To name the candidate explicitly, add `--source-root ../after`. The two roots must be different. The runner compiles both targets before opening a panel. For four samples per revision the order is A, B, B, A, A, B, B, A, with A the baseline. This gives each version two first and two second positions. Eight panels take about 2½ minutes after compilation. A single checkout can also produce a report.

- Choose one to five runs **per checkout**. An even number balances the order. The runner waits five seconds after compilation before the first sample.
- End other builds before measuring. Keep hardware, display scale and refresh rate, accessibility options, power mode and foreground workload consistent.
- The runner prints the median of the per-run means for each checkout. Keep the sample count and individual means with your comparison. Record the two revisions and toolchain separately.
- The optional JSON report contains timing, CPU values, sample order and medians. It omits paths, machine names, source identifiers, the environment and compiler output. If a sample is invalid the runner stops without writing a report. An existing report is never overwritten.
- To test the parser, ordering and file handling alone, run `python3 -I Scripts/benchmark-window/test_runner.py`. These checks need no compiler, desktop session or VPN.

## Measurement

- The optimized Swift 6 test target hosts the real SwiftUI `ContentView` in a 940 × 700 point nonactivating AppKit panel. It uses Russian localization and a stable list of two synthetic subscriptions with 98 nodes each. The second node appears connected in TUN mode. Latencies are fixed.
- The synthetic source calls `TrafficMonitor.apply` on absolute one-second deadlines. After about 3.5 seconds of warmup, the fixture measures 15 seconds with `ContinuousClock`.
- `meanCPU` equals 100 times the change in user plus system CPU seconds from `getrusage(RUSAGE_SELF)`, divided by elapsed seconds. 100% corresponds to one logical CPU. `perSecond` gives the same calculation for individual intervals.
- A valid result requires 15 visible-window checks, 15 updates, one sampler loop, unchanged node IDs, the same selected node, simulated TUN without a running core, network monitor, active probes or live control service, and an elapsed interval of 14.95 to 15.25 seconds. Visibility is sampled once per second. It does not guarantee every pixel was unobscured.
- The test process exits automatically after measurement and has a 32-second internal watchdog. The runner limits each process to 40 seconds and the main Swift build to ten minutes. An invalid sample or failed command stops the run and returns a nonzero exit status.

This isolates the window and its UI work. It excludes packet forwarding, real network probes, a live tunnel, background reconnection and the production app delegate. CPU time spent by WindowServer or a separate process is outside the measurement. The result cannot establish battery savings, total VPN cost or throughput.

## Isolation and maintenance

The runner generates a temporary, ad hoc signed app with a unique bundle identifier and temporary home and data directories. It builds from local Swift sources and copies only a localization resource. It does not edit the checkout. The Python standard library removes the temporary directory on normal exit.

The production entry point, Keychain implementation and privileged helper client are excluded. Test-only Swift extensions seed connection state and latency values without connecting. The store discards saves. The runner removes the opening probe and helper checks from a generated copy of `ContentView.swift` and substitutes the synthetic traffic task. The generated copies of `ConnectionManager` and `PingTester` abort with exit code 71 if a connection, latency test or country probe is requested. The wake probe and helper stubs also abort on unexpected transport requests. The fixture checks its connection state before presenting the panel and after the last timed interval. The panel ignores input and never runs the ordinary app startup path. The sandbox blocks networking, child processes, access to the production helper and writes outside the temporary workspace except for the null device.

Use only source trees you trust. The compiler runs before the panel sandbox starts. If startup code changes, review the overlay and offline assumptions before updating the runner. An unexpected startup task structure or a missing guarded method signature stops the build. Do not start the generated app directly.
