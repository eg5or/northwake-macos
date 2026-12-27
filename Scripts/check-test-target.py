"""Cross-check the committed Xcode test target against SwiftPM's test directory."""
from collections import Counter
import json
from pathlib import Path
import subprocess
import sys


def check(root):
    project = root / "Veil.xcodeproj/project.pbxproj"
    raw = subprocess.check_output(["plutil", "-convert", "json", "-o", "-", str(project)])
    objects = json.loads(raw)["objects"]
    target, = (v for v in objects.values()
               if v["isa"] == "PBXNativeTarget" and v["name"] == "VeilTests")
    phase, = (objects[key] for key in target["buildPhases"]
              if objects[key]["isa"] == "PBXSourcesBuildPhase")
    group, = (v for v in objects.values()
              if v["isa"] == "PBXGroup" and v.get("path") == "VeilTests")

    # The current Xcode project uses one flat group for Tests/VeilTests.
    actual = Counter()
    for key in phase["files"]:
        ref = objects[key]["fileRef"]
        if ref not in group["children"]:
            raise ValueError(f"{ref} does not belong to the VeilTests group")
        actual[objects[ref]["path"]] += 1
    directory = root / "Tests/VeilTests"
    expected = Counter(str(p.relative_to(directory)) for p in directory.rglob("*.swift"))
    if not expected or actual != expected:
        raise ValueError(f"VeilTests mismatch. Missing {sorted(expected - actual)}, "
                         f"extra or repeated {sorted(actual - expected)}")
    print(f"PASS VeilTests includes all {len(expected)} Swift test files exactly once.")


if __name__ == "__main__":
    try:
        check(Path(__file__).resolve().parents[1])
    except (OSError, KeyError, ValueError, subprocess.CalledProcessError) as error:
        sys.exit(f"Check the Xcode test target. {error}")
