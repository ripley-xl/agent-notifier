#!/usr/bin/env python3
"""Audit Agent Notifier remote SSH soak evidence directories."""

from __future__ import annotations

import argparse
import csv
import json
import re
import sys
from dataclasses import dataclass
from pathlib import Path


STATUS_RE = re.compile(r"^- Status:\s*(?P<status>\S+)\s*$", re.MULTILINE)
EXPECTED_EVIDENCE_SCHEMA = "agent-notifier.remote-ssh-soak.evidence.v1"
PRESETS = {
    "ssh-first-release": {
        "requirements": {
            "multi_host",
            "remote_mac",
            "sleep_wake",
            "outage",
            "gui_snapshots",
        },
        "require_evidence_json": True,
    },
}
NEXT_STEPS = {
    "multi_host": (
        "Run a structured multi-host smoke: "
        "scripts/soak-remote-ssh.sh --skip-validator --rounds 1 --iterations 1 "
        "--flap-cycles 1 --no-snapshots <ssh-host-a> <ssh-host-b>"
    ),
    "remote_mac": (
        "Find a non-loopback macOS SSH alias, then run the remote Mac sample: "
        "scripts/probe-ssh-aliases.py --require-remote-mac; "
        "scripts/soak-remote-ssh.sh --rounds 1 --require-remote-mac "
        "<mac-ssh-host-or-alias>"
    ),
    "sleep_wake": (
        "Run a real sleep/wake sample while the packaged app holds live SSH tunnels: "
        "scripts/soak-remote-ssh.sh --rounds 1 --sleep-wake-pause 300 "
        "--require-sleep-wake <ssh-host-or-alias>"
    ),
    "outage": (
        "Run a real VPN/network outage sample: "
        "scripts/soak-remote-ssh.sh --rounds 3 --require-outage "
        "--outage-down '<local command that disconnects VPN or network>' "
        "--outage-up '<local command that restores VPN or network>' <ssh-host-or-alias>"
    ),
    "gui_snapshots": (
        "Run a GUI snapshot smoke: "
        "scripts/soak-remote-ssh.sh --skip-validator --rounds 1 --iterations 1 "
        "--flap-cycles 1 <ssh-host-or-alias>"
    ),
    "evidence_json": (
        "Re-run old reports with the current scripts/soak-remote-ssh.sh so each report "
        "contains current-schema evidence.json."
    ),
}


def parse_key_value(path: Path) -> dict[str, str]:
    values: dict[str, str] = {}
    if not path.is_file():
        return values
    for line in path.read_text(encoding="utf-8", errors="replace").splitlines():
        if not line or "=" not in line:
            continue
        key, value = line.split("=", 1)
        values[key] = value
    return values


def parse_tsv(path: Path) -> list[dict[str, str]]:
    if not path.is_file():
        return []
    with path.open("r", encoding="utf-8", errors="replace", newline="") as file:
        return list(csv.DictReader(file, dialect="excel-tab"))


def parse_summary(path: Path) -> list[dict[str, str]]:
    rows: list[dict[str, str]] = []
    if not path.is_file():
        return rows
    with path.open("r", encoding="utf-8", errors="replace", newline="") as file:
        reader = csv.reader(file, dialect="excel-tab")
        for row in reader:
            if len(row) < 4:
                continue
            rows.append(
                {
                    "step": row[0],
                    "status": row[1],
                    "seconds": row[2],
                    "log": row[3],
                }
            )
    return rows


def load_evidence(path: Path) -> dict[str, object] | None:
    evidence_path = path / "evidence.json"
    if not evidence_path.is_file():
        return None
    try:
        payload = json.loads(evidence_path.read_text(encoding="utf-8", errors="replace"))
    except json.JSONDecodeError as exc:
        raise SystemExit(f"invalid evidence.json: {evidence_path}: {exc}") from exc
    if not isinstance(payload, dict):
        raise SystemExit(f"invalid evidence.json: {evidence_path}: expected object")
    return payload


def normalize_report_dir(value: str) -> Path:
    path = Path(value)
    if path.is_file():
        if path.name in {"manifest.txt", "summary.tsv", "host-facts.tsv", "report.md", "evidence.json"}:
            return path.parent
        raise SystemExit(f"unsupported report file: {path}")
    return path


@dataclass(frozen=True)
class Report:
    path: Path
    status: str
    manifest: dict[str, str]
    host_facts: list[dict[str, str]]
    summary: list[dict[str, str]]
    evidence: dict[str, object] | None

    @property
    def passed(self) -> bool:
        return self.status == "passed"

    @property
    def host_count(self) -> int:
        if self.host_facts:
            return len(self.host_facts)
        hosts = self.manifest.get("hosts", "").split()
        return len(hosts)

    @property
    def remote_mac_candidates(self) -> int:
        return sum(1 for row in self.host_facts if row.get("remote_mac_candidate") == "yes")

    @property
    def evidence_schema(self) -> str:
        if not self.evidence:
            return ""
        schema = self.evidence.get("schema")
        return schema if isinstance(schema, str) else ""

    @property
    def has_current_evidence_json(self) -> bool:
        return self.evidence_schema == EXPECTED_EVIDENCE_SCHEMA

    def has_passed_step(self, prefix: str) -> bool:
        return any(
            row.get("status") == "pass" and row.get("step", "").startswith(prefix)
            for row in self.summary
        )

    def evidence_coverage(self, name: str) -> bool | None:
        if not self.evidence or not self.has_current_evidence_json:
            return None
        coverage = self.evidence.get("coverage")
        if not isinstance(coverage, dict):
            return None
        value = coverage.get(name)
        return value if isinstance(value, bool) else None

    def step_logs(self, prefix: str) -> list[Path]:
        logs: list[Path] = []
        for row in self.summary:
            if not row.get("step", "").startswith(prefix):
                continue
            log = row.get("log", "")
            if log:
                logs.append(self.path / log)
        return logs

    def covers_multi_host(self) -> bool:
        evidence_value = self.evidence_coverage("multi_host")
        if evidence_value is not None:
            return evidence_value
        return self.passed and self.host_count >= 2 and self.has_passed_step("packaged-app-smoke-round-")

    def covers_remote_mac(self) -> bool:
        evidence_value = self.evidence_coverage("remote_mac")
        if evidence_value is not None:
            return evidence_value
        return self.passed and self.remote_mac_candidates > 0

    def covers_sleep_wake(self) -> bool:
        evidence_value = self.evidence_coverage("sleep_wake")
        if evidence_value is not None:
            return evidence_value
        return (
            self.passed
            and self.manifest.get("require_sleep_wake") == "yes"
            and self.has_passed_step("require-sleep-wake-after-start")
        )

    def covers_outage(self) -> bool:
        evidence_value = self.evidence_coverage("outage")
        if evidence_value is not None:
            return evidence_value
        if not (
            self.passed
            and self.manifest.get("require_outage") == "yes"
            and self.manifest.get("outage_enabled") == "yes"
            and self.has_passed_step("packaged-app-smoke-round-")
        ):
            return False

        combined_logs = "\n".join(
            log.read_text(encoding="utf-8", errors="replace")
            for log in self.step_logs("packaged-app-smoke-round-")
            if log.is_file()
        )
        return all(
            pattern.search(combined_logs)
            for pattern in (
                re.compile(r"SSH access available .*outage-\d+-before"),
                re.compile(r"SSH access unavailable .*outage-\d+-down"),
                re.compile(r"SSH access available .*outage-\d+-restored"),
                re.compile(r"RemoteManager recovered .* after SSH access outage"),
            )
        )

    def covers_gui_snapshots(self) -> bool:
        evidence_value = self.evidence_coverage("gui_snapshots")
        if evidence_value is not None:
            return evidence_value
        if not (self.passed and self.manifest.get("snapshots") in {"1", "yes", "true"}):
            return False
        snapshot_dir = self.manifest.get("snapshot_dir")
        if not snapshot_dir or snapshot_dir == "disabled":
            return False
        return any(Path(snapshot_dir).glob("**/*.png"))

    def as_dict(self) -> dict[str, object]:
        return {
            "path": str(self.path),
            "status": self.status,
            "run_id": self.manifest.get("run_id", ""),
            "hosts": self.manifest.get("hosts", ""),
            "host_count": self.host_count,
            "remote_mac_candidates": self.remote_mac_candidates,
            "has_evidence_json": self.evidence is not None,
            "evidence_schema": self.evidence_schema,
            "has_current_evidence_json": self.has_current_evidence_json,
            "covers_multi_host": self.covers_multi_host(),
            "covers_remote_mac": self.covers_remote_mac(),
            "covers_sleep_wake": self.covers_sleep_wake(),
            "covers_outage": self.covers_outage(),
            "covers_gui_snapshots": self.covers_gui_snapshots(),
        }


def load_report(path: Path) -> Report:
    evidence = load_evidence(path)
    report_md = path / "report.md"
    report_text = report_md.read_text(encoding="utf-8", errors="replace") if report_md.is_file() else ""
    status_match = STATUS_RE.search(report_text)
    evidence_status = evidence.get("status") if evidence else None
    if isinstance(evidence_status, str):
        status = evidence_status
    elif status_match:
        status = status_match.group("status")
    else:
        status = "unknown"
    return Report(
        path=path,
        status=status,
        manifest=parse_key_value(path / "manifest.txt"),
        host_facts=parse_tsv(path / "host-facts.tsv"),
        summary=parse_summary(path / "summary.tsv"),
        evidence=evidence,
    )


def main() -> int:
    parser = argparse.ArgumentParser(
        description="Audit remote SSH soak evidence directories."
    )
    parser.add_argument("reports", nargs="+", help="Report directories or report files")
    parser.add_argument(
        "--allow-failed",
        action="store_true",
        help="Do not fail solely because an input report has Status != passed.",
    )
    parser.add_argument("--require-multi-host", action="store_true")
    parser.add_argument("--require-remote-mac", action="store_true")
    parser.add_argument("--require-sleep-wake", action="store_true")
    parser.add_argument("--require-outage", action="store_true")
    parser.add_argument("--require-gui-snapshots", action="store_true")
    parser.add_argument(
        "--require-evidence-json",
        action="store_true",
        help=f"Require every input report to include {EXPECTED_EVIDENCE_SCHEMA}.",
    )
    parser.add_argument(
        "--preset",
        choices=sorted(PRESETS),
        help="Apply a named set of evidence gates.",
    )
    parser.add_argument("--json", action="store_true", help="Print machine-readable JSON")
    args = parser.parse_args()

    reports = [load_report(normalize_report_dir(value)) for value in args.reports]
    failures: list[str] = []
    missing_requirements: list[str] = []
    requested_requirements = {
        "multi_host": args.require_multi_host,
        "remote_mac": args.require_remote_mac,
        "sleep_wake": args.require_sleep_wake,
        "outage": args.require_outage,
        "gui_snapshots": args.require_gui_snapshots,
    }
    require_evidence_json = args.require_evidence_json

    if args.preset:
        preset = PRESETS[args.preset]
        for name in preset["requirements"]:
            requested_requirements[name] = True
        require_evidence_json = bool(preset["require_evidence_json"]) or require_evidence_json

    if not args.allow_failed:
        for report in reports:
            if not report.passed:
                failures.append(f"{report.path}: report status is {report.status!r}, expected 'passed'")

    if require_evidence_json:
        for report in reports:
            if not report.has_current_evidence_json:
                if "evidence_json" not in missing_requirements:
                    missing_requirements.append("evidence_json")
                if report.evidence is None:
                    failures.append(f"{report.path}: missing evidence.json")
                else:
                    failures.append(
                        f"{report.path}: evidence schema is {report.evidence_schema!r}, "
                        f"expected {EXPECTED_EVIDENCE_SCHEMA!r}"
                    )

    requirements = {
        "multi_host": (requested_requirements["multi_host"], Report.covers_multi_host),
        "remote_mac": (requested_requirements["remote_mac"], Report.covers_remote_mac),
        "sleep_wake": (requested_requirements["sleep_wake"], Report.covers_sleep_wake),
        "outage": (requested_requirements["outage"], Report.covers_outage),
        "gui_snapshots": (requested_requirements["gui_snapshots"], Report.covers_gui_snapshots),
    }

    coverage: dict[str, list[str]] = {}
    for name, (_, predicate) in requirements.items():
        coverage[name] = [str(report.path) for report in reports if predicate(report)]
    coverage["evidence_json"] = [
        str(report.path) for report in reports if report.has_current_evidence_json
    ]

    for name, (required, _) in requirements.items():
        if required and not coverage[name]:
            missing_requirements.append(name)
            failures.append(f"missing required evidence: {name}")

    next_steps = [
        {"requirement": name, "command": NEXT_STEPS[name]}
        for name in missing_requirements
        if name in NEXT_STEPS
    ]

    payload = {
        "ok": not failures,
        "preset": args.preset or "",
        "require_evidence_json": require_evidence_json,
        "expected_evidence_schema": EXPECTED_EVIDENCE_SCHEMA,
        "failures": failures,
        "next_steps": next_steps,
        "coverage": coverage,
        "reports": [report.as_dict() for report in reports],
    }

    if args.json:
        print(json.dumps(payload, indent=2, sort_keys=True))
    else:
        print(f"reports={len(reports)}")
        for name, paths in coverage.items():
            print(f"{name}={len(paths)}")
        for failure in failures:
            print(f"failure: {failure}", file=sys.stderr)
        for step in next_steps:
            print(
                f"next_step[{step['requirement']}]: {step['command']}",
                file=sys.stderr,
            )

    return 1 if failures else 0


if __name__ == "__main__":
    raise SystemExit(main())
