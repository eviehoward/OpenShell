# ODH Rust qualification suite

This standalone suite runs against an existing OpenShift gateway. See the
[gate runbook](../../../e2e/rust/tests/odh/README.md) for the current deployment
and teardown workflow.

List the standalone smoke selection from the repository root:

```shell
cargo nextest list --locked --manifest-path tests/suites/odh/Cargo.toml \
  --test odh -E 'test(/^smoke::/)'
```

Run the CLI lifecycle smoke test against a gateway registered with the CLI:

```shell
export OPENSHELL_GATEWAY=my-registered-gateway
export OPENSHELL_BIN=/absolute/path/to/openshell
cargo nextest run --locked --manifest-path tests/suites/odh/Cargo.toml \
  --test odh -E 'test(=smoke::sandbox::test_create_delete)'
```

For the image provenance scenario, point `oc` at the same OpenShift cluster
and set `NAMESPACE`, `RELEASE`, and `ALLOWED_IMAGE_REGISTRY_PREFIXES` for
the deployment. Set `OPENSHELL_E2E_RESULTS_DIR` to collect the evidence in a
specific directory. The gate runbook describes the provenance settings.
