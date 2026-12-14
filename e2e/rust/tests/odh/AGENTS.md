# Agent Instructions — Legacy ODH E2E Target

The standalone suite lives in [`tests/suites/odh`](../../../../tests/suites/odh).
Follow the [ODH gate runbook](../../../../odh/e2e-tests.md) for the tier plan,
runner, and test image. Keep new ODH test code in the standalone suite.

The legacy sources in this directory remain available during cutover
validation. Keep downstream-only commits identifiable with the `CARRY:`
prefix before the Conventional Commits title and sign them off for DCO.
