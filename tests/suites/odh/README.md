# ODH Rust qualification suite

This standalone suite covers OpenShell on OpenShift. The
[gate runbook](../../../odh/e2e-tests.md) lists each phase and shows how to
run a single test against an existing gateway.

List all standalone tests from the repository root.

```shell
cargo nextest list --locked --manifest-path tests/suites/odh/Cargo.toml --test odh
```

Use testkit for gateway connections and tracked sandbox and workspace cleanup.
Keep OpenShift-specific `oc` helpers in `odh_harness`. The gate entrypoint
owns gateway deployment and teardown.
