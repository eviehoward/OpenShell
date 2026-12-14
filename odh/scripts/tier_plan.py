#!/usr/bin/env python3
# SPDX-FileCopyrightText: Copyright (c) 2025-2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
# SPDX-License-Identifier: Apache-2.0
"""Validated, data-only resolver for downstream ODH gateway phases."""

from __future__ import annotations

import json
import re
import sys
import tomllib
from pathlib import Path

PLAN_FILE = Path(__file__).with_name("tiers.toml")
REPO_ROOT = PLAN_FILE.parents[2]
_BINARY = re.compile(r"[A-Za-z0-9_-]+\Z")
_FILTER = re.compile(r"[A-Za-z0-9_:]+\Z")
# The runners a phase may execute, in order. "nextest" runs the Rust test
# selection; "python" runs the upstream Python gateway E2E suite.
_RUNNERS = frozenset({"nextest", "python"})
_UPSTREAM_SUITES = ("conformance", "features")


def _validate_mode(mode_name: str, mode: dict) -> dict:
    if not isinstance(mode, dict):
        raise ValueError(f"mode {mode_name!r} must be a table")
    expected = mode.get("expected_helm_values")
    if not isinstance(expected, dict):
        raise ValueError(f"mode {mode_name!r} expected_helm_values must be a table")
    overlays = mode.get("helm_values", [])
    if not isinstance(overlays, list):
        raise ValueError(f"mode {mode_name!r} helm_values must be an array")
    for overlay in overlays:
        if not isinstance(overlay, str):
            raise ValueError(f"mode {mode_name!r} overlay path must be a string")
        candidate = (REPO_ROOT / overlay).resolve()
        if (
            Path(overlay).is_absolute()
            or not candidate.is_relative_to(REPO_ROOT)
            or not candidate.is_file()
        ):
            raise ValueError(f"unsafe or missing Helm overlay path: {overlay!r}")
    return {**mode, "helm_values": overlays}


def load_plan(tier: str, plan_path: Path = PLAN_FILE) -> dict:
    """Load and validate a tier, including all phase and mode references."""
    plan_path = Path(plan_path).resolve()
    with plan_path.open("rb") as stream:
        raw = tomllib.load(stream)
    modes = raw.get("modes", {})
    tiers = {key: value for key, value in raw.items() if key != "modes"}
    if not isinstance(modes, dict):
        raise ValueError("tier plan must define mode tables")
    for mode_name, mode in modes.items():
        _validate_mode(mode_name, mode)
    if tier not in tiers:
        raise ValueError(
            f"unknown tier {tier!r}; available: {', '.join(sorted(tiers))}"
        )
    entry = tiers[tier]
    if not isinstance(entry, dict):
        raise ValueError(f"tier {tier!r} must be a table")
    base_mode = entry.get("mode", "shared")
    phase_tables = [(base_mode, entry)]
    phase_tables.extend(
        (name, config)
        for name, config in entry.items()
        if name in modes and name != base_mode
    )
    names: set[str] = set()
    report_paths: set[str] = set()
    resolved = []
    for phase_name, phase_config in phase_tables:
        phase = phase_config
        if not isinstance(phase, dict):
            raise ValueError(f"phase {phase_name!r} in tier {tier!r} must be a table")
        name, mode_name = phase_name, phase.get("mode", phase_name)
        if not isinstance(name, str) or not _BINARY.fullmatch(name) or name in names:
            raise ValueError(f"invalid or duplicate phase name: {name!r}")
        names.add(name)
        if not isinstance(mode_name, str) or mode_name not in modes:
            raise ValueError(f"unknown mode {mode_name!r} in tier {tier!r}")
        runners = phase.get("runners", ["nextest"])
        if (
            not isinstance(runners, list)
            or not runners
            or any(
                not isinstance(runner, str) or runner not in _RUNNERS
                for runner in runners
            )
        ):
            raise ValueError(
                f"invalid runner in phase {name!r}; known: {', '.join(sorted(_RUNNERS))}"
            )
        if len(set(runners)) != len(runners):
            raise ValueError(f"duplicate runner in phase {name!r}")
        for runner in runners:
            report_path = f"{name}{'-python' if runner == 'python' else ''}"
            if report_path in report_paths:
                raise ValueError(
                    f"duplicate derived report path for phase {name!r}: {report_path!r}"
                )
            report_paths.add(report_path)
        upstream = {}
        for suite in _UPSTREAM_SUITES:
            key = f"{suite}_tests"
            tests = phase.get(key, [])
            if not isinstance(tests, list) or any(
                not isinstance(test, str)
                or not re.fullmatch(r"[A-Za-z0-9_]+(?:::[A-Za-z0-9_]+)*", test)
                for test in tests
            ):
                raise ValueError(f"invalid {suite} test name in phase {name!r}")
            if len(set(tests)) != len(tests):
                raise ValueError(f"duplicate {suite} test in phase {name!r}")
            upstream[key] = tests
        if {"upstream_tests", "upstream_test_exclusions"} & phase.keys():
            raise ValueError(f"legacy upstream selector in phase {name!r}")
        odh_filter = phase.get("odh_filter", "")
        if not isinstance(odh_filter, str) or (
            odh_filter and not _FILTER.fullmatch(odh_filter)
        ):
            raise ValueError(f"invalid ODH test filter in phase {name!r}")
        excluded_odh_filters = phase.get("excluded_odh_filters", [])
        if not isinstance(excluded_odh_filters, list) or any(
            not isinstance(prefix, str) or not _FILTER.fullmatch(prefix)
            for prefix in excluded_odh_filters
        ):
            raise ValueError(f"invalid excluded ODH test filter in phase {name!r}")
        if "include_image_provenance" in phase and not isinstance(
            phase["include_image_provenance"], bool
        ):
            raise ValueError(
                f"phase {name!r} include_image_provenance must be a boolean"
            )
        if "nextest" not in runners and (
            any(upstream.values())
            or odh_filter
            or excluded_odh_filters
            or phase.get("include_image_provenance", False)
        ):
            raise ValueError(
                f"phase {name!r} declares a nextest selection but runners omit nextest"
            )
        phase = {
            **phase,
            "name": name,
            "mode": mode_name,
            "runners": runners,
            **upstream,
            "odh_filter": odh_filter,
            "include_image_provenance": phase.get(
                "include_image_provenance",
                "nextest" in runners and mode_name == "shared",
            ),
        }
        if "nextest" in runners and not nextest_filters(phase):
            raise ValueError(f"phase {name!r} selects no tests")
        resolved.append(phase)
    return {"tier": tier, "phases": resolved, "modes": modes}


def resolve_phase(plan: dict, phase_name: str) -> dict:
    for phase in plan["phases"]:
        if phase["name"] == phase_name:
            return phase
    raise ValueError(f"unknown phase {phase_name!r} for tier {plan['tier']!r}")


def load_mode(mode_name: str, plan_path: Path = PLAN_FILE) -> dict:
    """Resolve a validated named mode for the deployment helper."""
    with Path(plan_path).open("rb") as stream:
        raw = tomllib.load(stream)
    modes = raw.get("modes", {})
    if not isinstance(modes, dict):
        raise ValueError("tier plan must define a modes table")
    if mode_name not in modes:
        raise ValueError(
            f"unknown mode {mode_name!r}; available: {', '.join(sorted(modes))}"
        )
    return _validate_mode(mode_name, modes[mode_name])


def nextest_filters(phase: dict) -> dict[str, str]:
    """Build a separate filter for each Cargo workspace."""
    filters = {}
    prefixes = []
    odh_filter = phase["odh_filter"]
    if odh_filter:
        prefixes.append(odh_filter)
    provenance = "smoke::image_provenance::"
    if phase["include_image_provenance"] and (
        not odh_filter or not provenance.startswith(odh_filter)
    ):
        prefixes.append(provenance)
    if prefixes:
        selection = " | ".join(f"test(/^{re.escape(prefix)}/)" for prefix in prefixes)
        excluded = " | ".join(
            f"test(/^{re.escape(prefix)}/)"
            for prefix in phase.get("excluded_odh_filters", [])
        )
        filters["odh"] = f"({selection}) - ({excluded})" if excluded else selection
    for suite in _UPSTREAM_SUITES:
        if tests := phase[f"{suite}_tests"]:
            filters[suite] = " | ".join(f"test(={test})" for test in tests)
    return filters


if __name__ == "__main__":
    try:
        if sys.argv[1] == "--mode":
            print(
                json.dumps(
                    load_mode(
                        sys.argv[2],
                        Path(sys.argv[3]) if len(sys.argv) > 3 else PLAN_FILE,
                    )
                )
            )
            raise SystemExit(0)
        plan = load_plan(
            sys.argv[1], Path(sys.argv[2]) if len(sys.argv) > 2 else PLAN_FILE
        )
        if len(sys.argv) > 3:
            phase = resolve_phase(plan, sys.argv[3])
            print(json.dumps({"phase": phase, "filters": nextest_filters(phase)}))
        else:
            print(json.dumps(plan))
    except (ValueError, OSError, tomllib.TOMLDecodeError) as exc:
        sys.exit(str(exc))
