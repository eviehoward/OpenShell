#!/usr/bin/env bash
# SPDX-FileCopyrightText: Copyright (c) 2025-2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
# SPDX-License-Identifier: Apache-2.0
# Run exactly one validated ODH tier phase.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
PYTHON_BIN="${PYTHON_BIN:-python3}"
# shellcheck source=e2e/support/conformance.sh
source "${ROOT}/e2e/support/conformance.sh"
list=0
if [[ "${1:-}" == --list ]]; then
	list=1
	shift
fi
if [[ ( "${list}" == 1 && $# -ne 2 ) || ( "${list}" == 0 && $# -ne 3 ) ]]; then
	echo "Usage: $0 <tier> <phase> <phase-report.xml> | --list <tier> <phase>" >&2
	exit 2
fi
TIER="$1"
PHASE="$2"
resolved="$("${PYTHON_BIN}" "${SCRIPT_DIR}/tier_plan.py" "${TIER}" "${SCRIPT_DIR}/tiers.toml" "${PHASE}")"
selections="$(printf '%s' "${resolved}" | "${PYTHON_BIN}" -c '
import json, sys
for suite, filterset in json.load(sys.stdin)["filters"].items():
    print(suite, filterset, sep="\t")
')"

suite_args() {
	local suite="$1" workspace="${ROOT}/tests/suites/$1"
	nextest_args=(--profile e2e-odh --config-file "${ROOT}/.config/nextest.toml")
	if [[ -n "${OPENSHELL_E2E_NEXTEST_ARCHIVE_DIR:-}" ]]; then
		nextest_args+=(--archive-file "${OPENSHELL_E2E_NEXTEST_ARCHIVE_DIR}/${suite}.tar.zst" --workspace-remap "${workspace}")
	else
		nextest_args+=(--locked --manifest-path "${workspace}/Cargo.toml")
		if [[ "${suite}" == features ]]; then
			nextest_args+=(--package connect-ssh-supervision)
		fi
	fi
}

if [[ -z "${selections}" ]]; then
	echo "ERROR: ${TIER}/${PHASE} has no Rust selection" >&2
	exit 2
fi

if [[ "${list}" == 1 ]]; then
	while IFS=$'\t' read -r suite filter; do
		[[ -n "${suite}" ]] || continue
		suite_args "${suite}"
		echo "==> ${TIER}/${PHASE} (${suite})"
		inventory="$(cargo nextest list "${nextest_args[@]}" --tool-config-file "odh:${SCRIPT_DIR}/nextest.toml" -E "${filter}" --message-format json)"
		printf '%s' "${inventory}" | "${PYTHON_BIN}" -c '
import json, sys
plan, suite = json.loads(sys.argv[1]), sys.argv[2]
tests = {
    name
    for binary in json.load(sys.stdin)["rust-suites"].values()
    for name, test in binary["testcases"].items()
    if test["filter-match"]["status"] == "matches" and not test["ignored"]
}
if not tests:
    sys.exit(f"No tests selected for {suite}")
if suite != "odh":
    missing = set(plan["phase"][f"{suite}_tests"]) - tests
    if missing:
        sys.exit(f"Missing {suite} tests: {sorted(missing)}")
for name in sorted(tests):
    print(name)
' "${resolved}" "${suite}"
	done <<< "${selections}"
	exit 0
fi

if [[ "${OPENSHELL_BIN:-}" == */* && "${OPENSHELL_BIN}" != /* ]]; then
	export OPENSHELL_BIN="${ROOT}/${OPENSHELL_BIN}"
fi
if [[ -z "${OPENSHELL_E2E_KUBE_CONTEXT_ACTIVE:-}" ]]; then
	OPENSHELL_E2E_KUBE_CONTEXT_ACTIVE="$(oc config current-context)"
	[[ -n "${OPENSHELL_E2E_KUBE_CONTEXT_ACTIVE}" ]] || {
		echo "ERROR: no active Kubernetes context for ODH tests" >&2
		exit 1
	}
	export OPENSHELL_E2E_KUBE_CONTEXT_ACTIVE
fi
export OPENSHELL_TEST_PYTHON_IMAGE="${OPENSHELL_TEST_PYTHON_IMAGE:-${E2E_PULLABLE_PYTHON_IMAGE}}"
OPENSHELL_E2E_GATEWAY_MODE="$(printf '%s' "${resolved}" | "${PYTHON_BIN}" -c 'import json,sys; print(json.load(sys.stdin)["phase"]["mode"])')"
export OPENSHELL_E2E_GATEWAY_MODE
REPORT="$3"
results_dir="${OPENSHELL_E2E_RESULTS_DIR:-${ROOT}/results}"
mkdir -p "${results_dir}"
results_dir="$(cd "${results_dir}" && pwd)"
export OPENSHELL_E2E_RESULTS_DIR="${results_dir}"

report_parent="$(cd "$(dirname "${REPORT}")" 2>/dev/null && pwd)" || {
	echo "ERROR: phase report parent directory does not exist" >&2
	exit 2
}
report_name="${REPORT##*/}"
if [[ "${report_parent}" != "${results_dir}" || "${report_name}" != *.xml ]]; then
	echo "ERROR: phase report must be an XML file directly inside ${results_dir}" >&2
	exit 2
fi
name="${report_name%.xml}"
report="${results_dir}/${report_name}"
if [[ ! "${name}" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; then
	echo "ERROR: invalid report name: ${name}" >&2
	exit 2
fi

rm -f "${report}" "${report%.xml}.html"
work_dir="$(mktemp -d)"
work_dir="$(cd "${work_dir}" && pwd)"
trap 'rm -rf -- "${work_dir}"' EXIT
status=0
suite_reports=()
nextest_pid=""
# Invoked by the signal traps below.
# shellcheck disable=SC2329
stop_nextest() {
	local signal="$1" code="$2"
	trap '' INT TERM
	if [[ -n "${nextest_pid}" ]]; then
		kill -"${signal}" "${nextest_pid}" 2>/dev/null || true
		wait "${nextest_pid}" || true
	fi
	exit "${code}"
}
trap 'stop_nextest TERM 130' INT
trap 'stop_nextest TERM 143' TERM
while IFS=$'\t' read -r suite filter; do
	junit_xml="${work_dir}/${suite}.xml"
	config_file="${work_dir}/${suite}.toml"
	"${PYTHON_BIN}" - "${SCRIPT_DIR}/nextest.toml" "${config_file}" "${junit_xml}" <<'PYCONFIG'
import json, pathlib, sys
source, destination, report = map(pathlib.Path, sys.argv[1:])
destination.write_text(source.read_text().replace(
    'path = "e2e-odh.xml"', f"path = {json.dumps(str(report), ensure_ascii=False)}"
))
PYCONFIG
	suite_reports+=("${junit_xml}")
	suite_args "${suite}"
	echo "==> Running ODH ${TIER}/${PHASE} (${suite}): ${filter}"
	cargo nextest run "${nextest_args[@]}" --tool-config-file "odh:${config_file}" --no-tests fail -E "${filter}" &
	nextest_pid=$!
	suite_status=0
	wait "${nextest_pid}" || suite_status=$?
	nextest_pid=""
	if [[ "${suite_status}" != 0 && "${status}" == 0 ]]; then status="${suite_status}"; fi
	if [[ ! -s "${junit_xml}" && "${status}" == 0 ]]; then status=1; fi
done <<< "${selections}"
trap - INT TERM

if "${PYTHON_BIN}" "${SCRIPT_DIR}/merge-e2e-odh-reports.py" --output "${report}" "${TIER}" "${suite_reports[@]}"; then
	if command -v xsltproc >/dev/null 2>&1; then
		xsltproc --stringparam title "${name}" "${ROOT}/scripts/junit-to-html.xsl" "${report}" > "${report%.xml}.html" || echo "WARNING: failed to render HTML report" >&2
	else
		echo "WARNING: xsltproc not found; HTML report unavailable" >&2
	fi
else
	[[ "${status}" != 0 ]] || status=1
fi
exit "${status}"
