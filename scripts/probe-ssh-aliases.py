#!/usr/bin/env python3
"""Probe SSH aliases for Agent Notifier remote evidence candidates."""

from __future__ import annotations

import argparse
import csv
import json
import socket
import subprocess
import sys
from dataclasses import asdict, dataclass
from datetime import datetime, timezone
from pathlib import Path


def discover_hosts(config: Path) -> list[str]:
    hosts: list[str] = []
    if not config.is_file():
        return hosts
    for line in config.read_text(encoding="utf-8", errors="replace").splitlines():
        stripped = line.strip()
        if not stripped or stripped.startswith("#"):
            continue
        parts = stripped.split()
        if not parts or parts[0].lower() != "host":
            continue
        for value in parts[1:]:
            if "*" in value or "?" in value:
                continue
            hosts.append(value)
    return sorted(dict.fromkeys(hosts))


def is_loopback_target(value: str) -> bool:
    lowered = value.lower()
    if lowered in {"localhost", "::1", "0.0.0.0"}:
        return True
    if lowered.startswith("localhost.") or lowered.startswith("127."):
        return True
    try:
        return socket.getaddrinfo(value, None)[0][4][0].startswith("127.")
    except socket.gaierror:
        return False


def run_command(args: list[str], timeout: int) -> tuple[int, str, str]:
    try:
        result = subprocess.run(
            args,
            check=False,
            capture_output=True,
            text=True,
            timeout=timeout,
        )
    except subprocess.TimeoutExpired as exc:
        stdout = exc.stdout if isinstance(exc.stdout, str) else ""
        stderr = exc.stderr if isinstance(exc.stderr, str) else ""
        return 124, stdout, stderr or f"timed out after {timeout}s"
    return result.returncode, result.stdout, result.stderr


def parse_key_values(output: str) -> dict[str, str]:
    values: dict[str, str] = {}
    for line in output.splitlines():
        if "=" not in line:
            continue
        key, value = line.split("=", 1)
        values[key] = value
    return values


def clean_cell(value: str) -> str:
    return " ".join(value.replace("\t", " ").replace("\r", " ").replace("\n", " ").split())


@dataclass(frozen=True)
class ProbeResult:
    alias: str
    ssh_target: str
    loopback_target: str
    reachable: str
    exit_code: int
    remote_hostname: str
    uname_s: str
    uname_m: str
    uname_r: str
    sw_vers_product_version: str
    remote_mac_candidate: str
    error: str


def resolve_ssh_target(host: str, ssh_args: list[str], timeout: int) -> str:
    code, stdout, _ = run_command(["ssh", *ssh_args, "-G", host], timeout)
    if code != 0:
        return host
    for line in stdout.splitlines():
        parts = line.split()
        if len(parts) >= 2 and parts[0].lower() == "hostname":
            return parts[1]
    return host


def probe_host(host: str, ssh_args: list[str], timeout: int) -> ProbeResult:
    target = resolve_ssh_target(host, ssh_args, timeout)
    loopback = is_loopback_target(target)
    remote_command = (
        'printf "hostname=%s\\n" "$(hostname 2>/dev/null || printf unknown)"; '
        'printf "uname_s=%s\\n" "$(uname -s 2>/dev/null || printf unknown)"; '
        'printf "uname_m=%s\\n" "$(uname -m 2>/dev/null || printf unknown)"; '
        'printf "uname_r=%s\\n" "$(uname -r 2>/dev/null || printf unknown)"; '
        'if command -v sw_vers >/dev/null 2>&1; then '
        'printf "sw_vers_product_version=%s\\n" "$(sw_vers -productVersion 2>/dev/null || printf unknown)"; '
        "else printf \"sw_vers_product_version=n/a\\n\"; fi"
    )
    command = [
        "ssh",
        "-n",
        "-S",
        "none",
        "-o",
        "BatchMode=yes",
        "-o",
        "ControlMaster=no",
        "-o",
        "ControlPersist=no",
        "-o",
        f"ConnectTimeout={timeout}",
        "-o",
        "ConnectionAttempts=1",
        "-o",
        "ClearAllForwardings=yes",
        "-o",
        "ForwardAgent=no",
        *ssh_args,
        host,
        remote_command,
    ]
    code, stdout, stderr = run_command(command, timeout + 5)
    values = parse_key_values(stdout)
    uname_s = values.get("uname_s", "unknown")
    reachable = code == 0
    remote_mac_candidate = reachable and uname_s == "Darwin" and not loopback
    return ProbeResult(
        alias=host,
        ssh_target=target,
        loopback_target="yes" if loopback else "no",
        reachable="yes" if reachable else "no",
        exit_code=code,
        remote_hostname=values.get("hostname", "unknown"),
        uname_s=uname_s,
        uname_m=values.get("uname_m", "unknown"),
        uname_r=values.get("uname_r", "unknown"),
        sw_vers_product_version=values.get("sw_vers_product_version", "n/a"),
        remote_mac_candidate="yes" if remote_mac_candidate else "no",
        error=clean_cell(stderr if code != 0 else ""),
    )


def write_tsv(results: list[ProbeResult], path: Path | None) -> None:
    fields = list(ProbeResult.__dataclass_fields__)
    if path:
        path.parent.mkdir(parents=True, exist_ok=True)
        file = path.open("w", encoding="utf-8", newline="")
        close_file = True
    else:
        file = sys.stdout
        close_file = False
    try:
        writer = csv.DictWriter(file, fieldnames=fields, dialect="excel-tab")
        writer.writeheader()
        for result in results:
            writer.writerow(asdict(result))
    finally:
        if close_file:
            file.close()


def write_json(results: list[ProbeResult], path: Path | None) -> None:
    payload = {
        "schema": "agent-notifier.ssh-alias-probe.v1",
        "generated_utc": datetime.now(timezone.utc)
        .replace(microsecond=0)
        .isoformat()
        .replace("+00:00", "Z"),
        "host_count": len(results),
        "remote_mac_candidates": [
            result.alias for result in results if result.remote_mac_candidate == "yes"
        ],
        "results": [asdict(result) for result in results],
    }
    output = json.dumps(payload, ensure_ascii=False, indent=2, sort_keys=True) + "\n"
    if path:
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(output, encoding="utf-8")
    else:
        sys.stdout.write(output)


def main() -> int:
    parser = argparse.ArgumentParser(
        description="Probe SSH aliases and identify non-loopback macOS candidates."
    )
    parser.add_argument("hosts", nargs="*", help="SSH hosts or aliases to probe")
    parser.add_argument(
        "--ssh-config",
        default=str(Path.home() / ".ssh" / "config"),
        help="SSH config used when no hosts are provided",
    )
    parser.add_argument("--ssh-arg", action="append", default=[], help="Extra ssh argument")
    parser.add_argument("--timeout", type=int, default=5, help="Connect timeout in seconds")
    parser.add_argument("--json", action="store_true", help="Print JSON instead of TSV")
    parser.add_argument(
        "--output-dir",
        help="Write ssh-alias-probe.tsv and ssh-alias-probe.json into this directory",
    )
    parser.add_argument(
        "--require-remote-mac",
        action="store_true",
        help="Exit non-zero unless at least one non-loopback Darwin SSH host is found",
    )
    args = parser.parse_args()

    hosts = list(dict.fromkeys(args.hosts or discover_hosts(Path(args.ssh_config).expanduser())))
    if not hosts:
        print("no SSH hosts to probe", file=sys.stderr)
        return 64

    results = [probe_host(host, args.ssh_arg, args.timeout) for host in hosts]
    if args.output_dir:
        output_dir = Path(args.output_dir)
        write_tsv(results, output_dir / "ssh-alias-probe.tsv")
        write_json(results, output_dir / "ssh-alias-probe.json")
        print(f"wrote SSH alias probe report: {output_dir}")
    elif args.json:
        write_json(results, None)
    else:
        write_tsv(results, None)

    if args.require_remote_mac and not any(
        result.remote_mac_candidate == "yes" for result in results
    ):
        print("missing non-loopback Darwin SSH host", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
