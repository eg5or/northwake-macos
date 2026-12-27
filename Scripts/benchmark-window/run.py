#!/usr/bin/env python3
"""Build a synthetic window in a private directory and measure its own CPU use."""
import argparse
import json
import math
import os
from pathlib import Path
import platform
import plistlib
import re
import shutil
import statistics
import subprocess
import sys
import tempfile
import time
import uuid

HERE = Path(__file__).resolve().parent
SANDBOX = "/usr/bin/sandbox-exec"
NAME = "NorthwakeWindowBenchmark"


def overlay(source):
    """Replace only the startup tasks of the known ContentView revisions."""
    def once(text, before, after):
        if text.count(before) != 1:
            raise ValueError(f"Review ContentView changes before running. Expected {before!r} once.")
        return text.replace(before, after)

    start = source.index("        .task {\n            pinger.mode =")
    end = source.index("        .onChange(", start)
    # Includes the optional, deferred opening probe on newer revisions.
    removed = source[start:end]
    if removed.count("pingAllIfUntested()") != 1:
        raise ValueError("Unexpected startup probe. Review offline assumptions.")
    source = source[:start] + source[end:]
    source = once(source, ".task { await refreshHelperStaleness() }", "")
    source = once(source, "await traffic.run(control: connection.controlClient)",
                  "await traffic.runOffline()")
    source = once(source, "if !pinger.hasResults { testPing() }", "return")
    if source.count(".task") != 1 or "await refreshHelperStaleness()" in source:
        raise ValueError("Unexpected background task. Review offline assumptions.")
    return source


def offline_hooks(source, signatures):
    """Trap transport or probe calls in the temporary copy before any work."""
    for signature in signatures:
        if source.count(signature) != 1:
            raise ValueError(f"Review offline guard for {signature!r} before running.")
        source = source.replace(signature, signature + "\n        OfflineIsolation.reject()")
    return source


def offline_manager(source):
    # Both connect and connectAndRemember go through beginConnect in newer
    # checkouts. Guard the shared body, leaving the forwarding methods intact.
    if re.search(r"\bfunc\s+(?:beginConnect|connectAndRemember)\s*\(", source):
        bodies = re.findall(
            r"private\s+func\s+beginConnect\s*\(\s*to\s+server:\s*ProxyConfig,\s*"
            r"forceTransportRefresh:\s*Bool,\s*remember:\s*Bool\s*\)\s*->\s*Bool\s*\{",
            source,
        )
        if len(bodies) != 1:
            raise ValueError("Review the shared connection entry point before running.")
        return offline_hooks(source, bodies)
    return offline_hooks(source, (
        "func connect(to server: ProxyConfig, forceTransportRefresh: Bool = false) {",
    ))


def environment(work, identifier):
    home = work / "home"
    for folder in ("home", "data", "temp", "cache"):
        (work / folder).mkdir(mode=0o700)
    env = {
        "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
        "HOME": str(home), "CFFIXED_USER_HOME": str(home),
        "TMPDIR": str(work / "temp"), "CLANG_MODULE_CACHE_PATH": str(work / "cache"),
        "BENCH_ROOT": str(work), "BENCH_ID": identifier,
        "NORTHWAKE_DATA_DIR": str(work / "data"),
    }
    if "DEVELOPER_DIR" in os.environ:
        env["DEVELOPER_DIR"] = os.environ["DEVELOPER_DIR"]
    return env


def build(root, work, env):
    sources = root / "Sources"
    client = sources / "Veil"
    helper = (sources / "VeilHelperKit/HelperProtocol.swift").read_text()
    service = re.search(r'machServiceName\s*=\s*"([a-zA-Z0-9.-]+\.helper)"', helper)
    if not service:
        raise ValueError("Cannot identify the privileged service to block.")
    (work / "ContentView.swift").write_text(overlay((client / "Views/ContentView.swift").read_text()))

    # Concatenation allows test-only extensions to seed private setters. The
    # actual source files remain unmodified. Omit production entry and services.
    merged = [client / "Core/ConnectionManager.swift", client / "Core/PingTester.swift"]
    entry = work / "Entry.swift"
    manager = offline_manager(merged[0].read_text())
    pinger = offline_hooks(merged[1].read_text(), (
        "func test(_ servers: [ProxyConfig], tunActive: Bool = false, timeout: TimeInterval = 3.0) {",
        "apply: @escaping @MainActor ([UUID: String]) -> Void) {",
    ))
    entry.write_text("\n".join((manager, pinger, (HERE / "WindowFixture.swift").read_text())))
    omit = {*merged, client / "Entry.swift", client / "Views/ContentView.swift",
            client / "Core/Keychain.swift", client / "Core/PrivilegedHelper.swift"}
    files = sorted(set(client.rglob("*.swift")) - omit)
    files.extend([entry, work / "ContentView.swift", HERE / "OfflineServices.swift"])

    bundle = work / (NAME + ".app")
    contents = bundle / "Contents"
    binary = contents / "MacOS" / NAME
    binary.parent.mkdir(parents=True)
    locale = "ru.lproj"
    strings = client / "Resources/Localizations" / locale / "Localizable.strings"
    localized = contents / "Resources" / locale
    localized.mkdir(parents=True)
    shutil.copyfile(strings, localized / strings.name)
    info = {"CFBundleIdentifier": env["BENCH_ID"], "CFBundleName": NAME,
            "CFBundleExecutable": NAME, "CFBundlePackageType": "APPL",
            "CFBundleDevelopmentRegion": "en", "LSUIElement": True, "CFBundleVersion": "1"}
    (contents / "Info.plist").write_bytes(plistlib.dumps(info))

    def command(*args, timeout=60):
        subprocess.run(args, cwd=work, env=env, check=True, timeout=timeout)

    sdk = subprocess.check_output(["/usr/bin/xcrun", "--sdk", "macosx", "--show-sdk-path"],
                                  cwd=work, env=env, timeout=30, text=True).strip()
    flags = ["/usr/bin/swiftc", "-swift-version", "6", "-O", "-whole-module-optimization",
             "-sdk", sdk, "-target", platform.machine() + "-apple-macosx14.0",
             "-module-cache-path", work / "cache", "-I", work, "-parse-as-library"]
    for module in ("VeilHelperKit", "VeilWidgetShared"):
        command(*flags, "-emit-library", "-static", "-emit-module", "-module-name", module,
                "-emit-module-path", work / (module + ".swiftmodule"),
                *sorted((sources / module).glob("*.swift")), "-o", work / ("lib" + module + ".a"),
                timeout=120)
    command(*flags, "-module-name", "OfflineBench", "-num-threads", "2",
            "-L", work, "-lVeilHelperKit", "-lVeilWidgetShared", *files, "-o", binary, timeout=600)
    command("/usr/bin/codesign", "--force", "--sign", "-", "--identifier", env["BENCH_ID"], bundle)
    command("/usr/bin/codesign", "--verify", "--strict", bundle)
    return binary, service.group(1)


def prepare(root, work):
    env = environment(work, "local.northwake.WindowBenchmark." + uuid.uuid4().hex)
    print("Compiling the offline window. This may take a few minutes.", flush=True)
    binary, helper = build(root, work, env)
    library = Path.home() / "Library"
    params = {
        "WORKSPACE": work, "HELPER": helper, "LIVE_KEYCHAINS": library / "Keychains",
        "LIVE_DATA": library / "Application Support/Northwake",
        "LIVE_PREFS": library / "Preferences" / (helper[:-len(".helper")] + ".plist"),
    }
    args = [SANDBOX, "-f", HERE / "window.sb"]
    for key, value in params.items():
        args.extend(["-D", f"{key}={value}"])
    args.extend([binary, "-ApplePersistenceIgnoreState", "YES"])
    return args, env, work


def read_sample(text):
    """Keep numeric observations only. Reject partial or inconsistent samples."""
    status = "groups=2 nodes=196 connected=synthetic visible=15/15 rates=15 samplerLoops=1 valid=true"
    lines = text.splitlines()
    if lines.count(status) != 1:
        raise ValueError("Invalid sample. Check that the entire test window stayed visible.")
    index = lines.index(status)
    if index + 3 != len(lines):
        raise ValueError("Incomplete or unexpected measurement output.")
    timing = re.fullmatch(r"wallSeconds=([0-9.]+) cpuSeconds=([0-9.]+) meanCPU=([0-9.]+)%", lines[index+1])
    intervals = re.fullmatch(r"perSecond=([0-9.,]+)", lines[index+2])
    if not timing or not intervals:
        raise ValueError("Missing benchmark timings.")
    wall, cpu, mean = map(float, timing.groups())
    values = [float(v) for v in intervals[1].split(",")]
    if (len(values) != 15 or not 14.95 <= wall <= 15.25
            or not all(math.isfinite(v) for v in [mean, cpu, *values])
            or not math.isclose(mean, 100 * cpu / wall, abs_tol=0.001, rel_tol=0.00001)):
        raise ValueError("Unexpected sample duration, CPU time or interval count.")
    return {"wallSeconds": wall, "cpuSeconds": cpu, "meanCPU": mean, "perSecond": values}


def schedule(runs, compare):
    for i in range(runs):
        if not compare:
            yield "candidate"
        elif i % 2:
            yield from ("candidate", "baseline")
        else:
            yield from ("baseline", "candidate")


def measure(prepared, runs):
    print("Build complete. Waiting 5 seconds before opening the test panel.", flush=True)
    time.sleep(5)
    order = list(schedule(runs, "baseline" in prepared))
    samples = []
    for i, label in enumerate(order, 1):
        args, env, work = prepared[label]
        print(f"Run {i}/{len(order)} ({label})", flush=True)
        result = subprocess.run(args, cwd=work, env=env, timeout=40, stdout=subprocess.PIPE,
                                text=True, encoding="utf-8")
        print(result.stdout, end="", flush=True)
        result.check_returncode()
        samples.append({"source": label, **read_sample(result.stdout)})
    medians = {}
    for label in prepared:
        values = [s["meanCPU"] for s in samples if s["source"] == label]
        medians[label] = round(statistics.median(values), 4)
        print(f"{label} medianCPU={medians[label]:.4f}% (n={len(values)})")
    return {"format": 1, "unit": "percent of one logical CPU", "samples": samples,
            "medianCPU": medians}


def benchmark(root, runs, work, *, build_only, baseline=None, report=None):
    roots = {"candidate": root} if baseline is None else {"baseline": baseline, "candidate": root}
    prepared = {}
    for label, checkout in roots.items():
        folder = work / label
        folder.mkdir(mode=0o700)
        print(f"Preparing {label}", flush=True)
        prepared[label] = prepare(checkout, folder)
    if build_only:
        print("Offline build verified. No app launched or CPU samples collected.")
        return
    data = measure(prepared, runs)
    if report is not None:
        # Never overwrite existing files or store compiler output, paths or environment data.
        with report.open("x", encoding="utf-8") as file:
            json.dump(data, file, allow_nan=False, indent=2)
            file.write("\n")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--source-root", type=Path, default=HERE.parent.parent,
                        help="Root of a trusted local macOS checkout to compile")
    parser.add_argument("--baseline-root", type=Path,
                        help="Also compile a second checkout and alternate run order between pairs")
    parser.add_argument("--report", type=Path,
                        help="Create a new JSON file with validated samples and median CPU use")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--build-only", action="store_true",
                      help="Compile and verify the temporary app without opening a window")
    mode.add_argument("--runs", type=int, default=1, choices=range(1, 6),
                      help="Number of samples for each checkout")
    args = parser.parse_args()
    if args.baseline_root and args.source_root.resolve() == args.baseline_root.resolve():
        parser.error("Choose different directories for baseline and candidate.")
    if args.build_only and args.report:
        parser.error("--report requires a measurement.")
    if args.report and (args.report.exists() or args.report.is_symlink() or not args.report.parent.is_dir()):
        parser.error("--report needs a new file in an existing directory.")
    if sys.platform != "darwin":
        parser.error("The benchmark requires macOS.")
    if not args.build_only and not os.access(SANDBOX, os.X_OK):
        parser.error("A macOS desktop with sandbox-exec is required for measurement.")
    if os.geteuid() == 0:
        parser.error("Run as a regular desktop user.")
    try:
        with tempfile.TemporaryDirectory(prefix="window-bench-") as work:
            benchmark(args.source_root.resolve(), args.runs, Path(work).resolve(),
                      build_only=args.build_only, report=args.report,
                      baseline=args.baseline_root.resolve() if args.baseline_root else None)
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        if isinstance(error, subprocess.CalledProcessError):
            print(f"{Path(error.cmd[0]).name} exited with status {error.returncode}", file=sys.stderr)
        else:
            print(error, file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
