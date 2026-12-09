"""Collect content-free metadata from the single hosted Studio inspector test."""
import json
import math
import os
from pathlib import Path
import re
import subprocess
import tempfile

CASE = "test_all_studio_inspector_tabs_route_to_real_panels_and_report_selection"
TABS = {"draft", "beats", "craft", "outline", "them", "saved"}
PHASES = {"before", "after"}
STRINGS = TABS | PHASES | {"inspector_tab", "touch", "appeared", "routed", "entered", "applied", "observed"}
KEYS = TABS | {
    "kind", "time", "phase", "requested", "previous", "selection", "snapshotAvailable",
    "drawerFrame", "selected", "tabFrames", "panelFrames", "panelIntersectsDrawer",
    "events", "x", "y",
}
COUNTS = ("totalTestCount", "passedTests", "failedTests", "skippedTests", "expectedFailures")
NAME = re.compile(r"^Inspector-(draft|beats|craft|outline|them|saved)-(before|after)(?:[._ -].*)?$")


def allowed(value, depth=0):
    if depth > 5:
        return False
    if isinstance(value, dict):
        return value.keys() <= KEYS and all(allowed(item, depth + 1) for item in value.values())
    if isinstance(value, list):
        return len(value) <= 32 and all(allowed(item, depth + 1) for item in value)
    if isinstance(value, str):
        return value in STRINGS
    return isinstance(value, (int, float)) and math.isfinite(value)


def read_trace(directory):
    manifest = json.loads((directory / "manifest.json").read_text())
    trace = {}
    for case in manifest:
        if case.get("testIdentifier", "").removesuffix("()").split("/")[-1] != CASE:
            continue
        for attachment in case["attachments"]:
            match = NAME.fullmatch(attachment["suggestedHumanReadableName"])
            if not match:
                continue
            tab, phase = match.groups()
            filename = attachment["exportedFileName"]
            file = directory / filename
            if file.parent != directory or file.is_symlink() or file.stat().st_size > 32768:
                raise ValueError("Unexpected attachment path or size")
            details = json.loads(file.read_text())
            key = f"{tab}-{phase}"
            if (key in trace or not isinstance(details, dict) or not allowed(details)
                    or details.get("requested") != tab or details.get("phase") != phase
                    or type(details.get("snapshotAvailable")) is not bool):
                raise ValueError("Unexpected inspector observation")
            trace[key] = details
    return trace


def collect(root, outcome, head):
    report = {"head": head, "test": CASE, "stepOutcome": outcome, "counts": {}, "trace": {}}
    bundle = str(root / "inspector.xcresult")
    try:
        summary = json.loads(subprocess.check_output(
            ["xcrun", "xcresulttool", "get", "test-results", "summary", "--path", bundle],
            stderr=subprocess.DEVNULL))
        report["counts"] = {key: summary[key] for key in COUNTS if type(summary.get(key)) is int}
        with tempfile.TemporaryDirectory(dir=root) as export:
            subprocess.run(["xcrun", "xcresulttool", "export", "attachments", "--path", bundle,
                            "--output-path", export], check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            report["trace"] = read_trace(Path(export))
    except (OSError, subprocess.SubprocessError, ValueError, KeyError, TypeError):
        report["collectionError"] = "The result or its inspector trace could not be verified."
    (root / "inspector-observation.json").write_text(json.dumps(report, indent=2) + "\n")
    counts = report["counts"]
    if counts.get("totalTestCount") != 1 or not report["trace"] or "collectionError" in report:
        return False
    if outcome == "success":
        return counts.get("passedTests") == 1 and len(report["trace"]) == len(TABS) * len(PHASES)
    return True


if __name__ == "__main__":
    raise SystemExit(0 if collect(Path(os.environ["RUNNER_TEMP"]), os.environ["TEST_OUTCOME"],
                                  os.environ["GITHUB_SHA"]) else 1)
