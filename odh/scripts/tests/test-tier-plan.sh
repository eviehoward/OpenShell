#!/usr/bin/env bash
# SPDX-FileCopyrightText: Copyright (c) 2025-2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
# SPDX-License-Identifier: Apache-2.0
#
# Exercise the tier plan resolver's runner support: the python tier is plan
# data (no entrypoint special case), a phase may run several runners, the
# python runner reports are phase-scoped, unknown runners are rejected, and a
# python-only phase needs no nextest test selection.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "${SCRIPT_DIR}/../../.." && pwd)"
PLAN_RESOLVER="${ROOT}/odh/scripts/tier_plan.py"
TIERS_FILE="${ROOT}/odh/scripts/tiers.toml"

PYTHON_BIN="${PYTHON_BIN:-$(command -v python3)}"

plan_json() {
	"${PYTHON_BIN}" "${PLAN_RESOLVER}" "$1" "${TIERS_FILE}"
}

expect_error() {
	local label="$1" tier="$2"
	if plan_json "${tier}" > /dev/null 2>&1; then
		echo "FAIL: ${label} resolved, expected a validation error" >&2
		return 1
	fi
	echo "ok: ${label} rejected"
}

echo ">> the python tier resolves from plan data with the python runner only"
python_plan="$(plan_json python)"
python_phases="$(printf '%s' "${python_plan}" | "${PYTHON_BIN}" -c '
import json, sys
plan = json.load(sys.stdin)
phases = plan["phases"]
assert len(phases) == 1, "expected 1 phase, got %d" % len(phases)
phase = phases[0]
assert phase["mode"] == "shared", phase["mode"]
assert phase["runners"] == ["python"], phase["runners"]
print("ok")
')"
printf '%s\n' "${python_phases}"

echo ">> tier2's shared phase runs nextest and the python ride-along as data"
tier2_plan="$(plan_json tier2)"
printf '%s' "${tier2_plan}" | "${PYTHON_BIN}" -c '
import json, sys
plan = json.load(sys.stdin)
shared = next(p for p in plan["phases"] if p["name"] == "shared")
assert shared["runners"] == ["nextest", "python"], shared["runners"]
managed = next(p for p in plan["phases"] if p["name"] == "managed")
assert managed["runners"] == ["nextest"], managed["runners"]
print("ok")
'

echo ">> tiers without a runners key default to nextest only"
printf '%s' "$(plan_json smoke)" | "${PYTHON_BIN}" -c '
import json, sys
plan = json.load(sys.stdin)
assert all(p["runners"] == ["nextest"] for p in plan["phases"])
print("ok")
'

echo ">> every declared tier still resolves"
while IFS= read -r tier; do
	plan_json "${tier}" > /dev/null || {
		echo "FAIL: tier ${tier} stopped resolving" >&2
		exit 1
	}
done < <("${PYTHON_BIN}" -c '
import sys, tomllib
with open(sys.argv[1], "rb") as stream:
    raw = tomllib.load(stream)
for key in raw:
    if key not in {"modes"}:
        print(key)
' "${TIERS_FILE}")
echo "ok: all tiers resolve"

echo ">> only the four quality-gate tiers and standalone python lane are available"
"${PYTHON_BIN}" -c '
import sys, tomllib
with open(sys.argv[1], "rb") as stream:
    raw = tomllib.load(stream)
tiers = set(raw) - {"modes"}
assert tiers == {"smoke", "tier1", "tier2", "tier3", "python"}, tiers
' "${TIERS_FILE}"
expect_error "removed ODH-wide tier" odh
expect_error "removed full tier" full

echo ">> filters are scoped to their standalone suite and phase"
"${PYTHON_BIN}" - "${PLAN_RESOLVER}" <<'PYTEST'
import importlib.util
import sys
from pathlib import Path

spec = importlib.util.spec_from_file_location("tier_plan", Path(sys.argv[1]))
resolver = importlib.util.module_from_spec(spec)
spec.loader.exec_module(resolver)
expected = {
    ("smoke", "shared"): {"odh"},
    ("tier1", "shared"): {"odh", "conformance", "features"},
    ("tier2", "shared"): {"odh", "conformance"},
    ("tier2", "managed"): {"odh"},
    ("tier3", "shared"): {"odh"},
    ("python", "shared"): set(),
}
for (tier, mode), suites in expected.items():
    phase = resolver.resolve_phase(resolver.load_plan(tier), mode)
    filters = resolver.nextest_filters(phase)
    assert set(filters) == suites, (tier, mode, filters)
    if tier == "tier1":
        assert len(phase["conformance_tests"]) == 17, phase
        assert len(phase["features_tests"]) == 2, phase
    if tier == "tier2" and mode == "shared":
        assert len(phase["conformance_tests"]) == 2, phase
        assert "- (test(/^tier2::managed_identity::/))" in filters["odh"], filters
    if tier == "tier3":
        assert filters["odh"] == "test(/^smoke::image_provenance::/)", filters
print("ok: filters are scoped by suite")
PYTEST

echo ">> validation: unknown runner, phase-scoped python runner, python-only without selection"
WORKDIR="$(mktemp -d)"
trap 'rm -rf "${WORKDIR}"' EXIT

sed 's/^runners = \["python"\]$/runners = ["pythn"]/' "${TIERS_FILE}" > "${WORKDIR}/bad-runner.toml"
if "${PYTHON_BIN}" "${PLAN_RESOLVER}" python "${WORKDIR}/bad-runner.toml" > /dev/null 2>&1; then
	echo "FAIL: unknown runner accepted" >&2
	exit 1
fi
echo "ok: unknown runner rejected"

cp "${TIERS_FILE}" "${WORKDIR}/dup-python.toml"
printf '\n[python.managed]\ndescription = "second python phase"\nrunners = ["python"]\n' >> "${WORKDIR}/dup-python.toml"
if ! duplicate_plan="$("${PYTHON_BIN}" "${PLAN_RESOLVER}" python "${WORKDIR}/dup-python.toml")"; then
	echo "FAIL: phase-scoped python runners were rejected" >&2
	exit 1
fi
if [[ "${duplicate_plan}" != *'"name": "managed"'* ]]; then
	echo "FAIL: second python phase did not resolve" >&2
	exit 1
fi
echo "ok: python runner may appear in multiple phases"

cp "${TIERS_FILE}" "${WORKDIR}/python-rust-selection.toml"
sed_in_place() {
	if sed --version > /dev/null 2>&1; then
		sed -i "$@"
	else
		sed -i '' "$@"
	fi
}
sed_in_place '/^runners = \["python"\]$/a\
conformance_tests = ["workspaces::workspace_full_crud_lifecycle"]' "${WORKDIR}/python-rust-selection.toml"
if selection_error="$("${PYTHON_BIN}" "${PLAN_RESOLVER}" python "${WORKDIR}/python-rust-selection.toml" 2>&1)"; then
	echo "FAIL: python-only phase accepted a nextest selection" >&2
	exit 1
fi
if [[ "${selection_error}" != *"runners omit nextest"* ]]; then
	echo "FAIL: expected python/nextest selection validation, got: ${selection_error}" >&2
	exit 1
fi
echo "ok: python-only phase rejects a nextest selection"

sed 's/^runners = \["python"\]$/runners = ["python", "python"]/' "${TIERS_FILE}" > "${WORKDIR}/same-phase-duplicate.toml"
if duplicate_phase_error="$("${PYTHON_BIN}" "${PLAN_RESOLVER}" python "${WORKDIR}/same-phase-duplicate.toml" 2>&1)"; then
	echo "FAIL: duplicate runner within one phase accepted" >&2
	exit 1
fi
if [[ "${duplicate_phase_error}" != *"duplicate runner"* ]]; then
	echo "FAIL: expected same-phase duplicate validation, got: ${duplicate_phase_error}" >&2
	exit 1
fi
echo "ok: duplicate runner within one phase rejected"

cp "${TIERS_FILE}" "${WORKDIR}/duplicate-report-path.toml"
cat >> "${WORKDIR}/duplicate-report-path.toml" <<'TOML'

[modes.shared-python]
expected_helm_values = { server = { drivers = { kubernetes = { workspaceMode = "shared" } } } }

[python.shared-python]
description = "report path collision"
mode = "shared-python"
runners = ["nextest"]
conformance_tests = ["workspaces::workspace_full_crud_lifecycle"]
TOML
if report_path_error="$("${PYTHON_BIN}" "${PLAN_RESOLVER}" python "${WORKDIR}/duplicate-report-path.toml" 2>&1)"; then
	echo "FAIL: duplicate derived report path accepted" >&2
	exit 1
fi
if [[ "${report_path_error}" != *"duplicate derived report path"* ]]; then
	echo "FAIL: expected report-path validation, got: ${report_path_error}" >&2
	exit 1
fi
echo "ok: duplicate derived report paths rejected"

echo ">> all selected suites contribute JUnit when one suite fails"
mkdir -p "${WORKDIR}/bin" "${WORKDIR}/reports"
cat > "${WORKDIR}/bin/cargo" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
[[ "$1" == nextest && "$2" == run ]]
shift 2
while [[ $# -gt 0 ]]; do
	case "$1" in
		--manifest-path) manifest="$2"; shift ;;
		--tool-config-file) config="${2#odh:}"; shift ;;
	esac
	shift
done
suite="$(basename "$(dirname "${manifest}")")"
report="$(sed -n 's/^path = "\(.*\)"$/\1/p' "${config}")"
case "${suite}" in
	odh)
		echo '<testsuite><testcase name="odh-fails"><failure/></testcase></testsuite>' > "${report}"
		exit 100
		;;
	conformance|features)
		echo "<testsuite><testcase name='${suite}-passes'/></testsuite>" > "${report}"
		;;
	*) exit 2 ;;
esac
SH
chmod +x "${WORKDIR}/bin/cargo"

phase_report="${WORKDIR}/reports/e2e-odh-tier1-shared.xml"
status=0
PATH="${WORKDIR}/bin:${PATH}" \
	PYTHON_BIN="${PYTHON_BIN}" \
	OPENSHELL_E2E_KUBE_CONTEXT_ACTIVE=fixture \
	OPENSHELL_E2E_NEXTEST_ARCHIVE_DIR='' \
	OPENSHELL_E2E_RESULTS_DIR="${WORKDIR}/reports" \
	"${ROOT}/odh/scripts/run-odh-test-tier.sh" tier1 shared "${phase_report}" || status=$?
[[ "${status}" == 100 ]]
"${PYTHON_BIN}" - "${phase_report}" <<'PYTEST'
import sys
import xml.etree.ElementTree as ET

root = ET.parse(sys.argv[1]).getroot()
assert root.attrib["tests"] == "3" and root.attrib["failures"] == "1"
assert root.find("./testsuite/testcase[@name='odh-fails']/failure") is not None
assert root.find("./testsuite/testcase[@name='conformance-passes']") is not None
assert root.find("./testsuite/testcase[@name='features-passes']") is not None
PYTEST

echo "tier plan runner checks passed"
