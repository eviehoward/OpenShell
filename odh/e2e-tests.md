# ODH Downstream E2E Tests

The downstream OpenShift tests live in [`tests/suites/odh`](../tests/suites/odh).
The [tier plan](scripts/tiers.toml) selects ODH and upstream conformance tests
for each gateway phase. The shared entrypoint deploys and tears down each
phase's gateway.

| Gate | Gateway mode | Coverage |
|---|---|---|
| Smoke | Shared | Gateway reachability, real CLI sandbox create/exec/delete, image provenance |
| Tier 1 | Shared | ODH SELinux checks and selected upstream CLI, sandbox lifecycle, Landlock, and SSH supervision cases |
| Tier 2 | Shared, then managed | ODH NetworkPolicy checks, upstream workspace conformance, and the Python gateway lane in shared mode. Managed mode checks SCC identity isolation. The upstream namespace lifecycle selection is pending the downstream sync. |
| Tier 3 | Shared | Image provenance. No dedicated Tier 3 scenarios are currently selected. |

The Tier 1 on-failure restart case uses the pinned pullable Python workload
from `e2e/support/conformance.sh`. Set `OPENSHELL_TEST_PYTHON_IMAGE` to the
equivalent image in an accessible registry if needed.

Each shared Rust phase includes image provenance. Use the list commands below
to see exact test names. The Rust phase runner runs each selected workspace
through nextest using [the ODH profile](scripts/nextest.toml). The profile
serializes node audits across test processes and gives managed cases more
time for cold starts and cleanup.

Add OpenShift scenarios under the appropriate suite tier and declare the new
module in its `mod.rs`. Add exact upstream test names to
`conformance_tests` or `features_tests` in the phase. For a new gateway mode, declare its overlay
paths and expected deployed Helm values under `[modes.<name>]`.

### Coverage gaps before cutover

- **Tier 1 SELinux audit reporting.** PR 1 replaces the local result combiner
  with testkit cleanup hooks. The old `audited_scenario_keeps_both_failures`
  unit test exercised that combiner. Testkit's
  `failing_cleanup_does_not_replace_the_body_error` checks that cleanup
  failures preserve the scenario error, and testkit logs cleanup errors
  separately. The current gate lists 31 cases. The map's 32 included the
  old unit test.
- **Tier 1 SSH supervision.** Both cases require a Linux test host. Upstream
  documents a reconnect problem through Kubernetes port-forwarding
  ([#4445](https://github.com/ai-openshell/openshell/issues/4445)). Validate
  the cases through the downstream OpenShift Route.
- **Tier 2 managed workspace.** Add the four managed namespace cases
  (labels, isolation, conflicting ownership, and multi-sandbox lifecycle)
  and the invalid-name conformance case once they reach this branch.
  The multi-sandbox case also covers namespace survival and deletion.
  The stop/pod-disappearance case applied to Sandbox API v1alpha1.
  Keep the two existing exclusions.
  `managed_gateway_cannot_read_or_modify_workspace_secrets` expects
  unrestricted reads, while the gateway can read only named source Secrets.
  `managed_supervisor_reads_client_tls_from_its_bootstrap_secret` expects
  a client certificate in the supervisor bootstrap Secret. The driver stages
  only the CA certificate.

`tier2::network_policy` creates a probe Pod and applies the workload boundary
labels to verify that the namespace-wide workload egress fence is enforced. The
test reads Services and NetworkPolicies, so the test identity needs the
following RBAC permissions in the sandbox namespace:

```yaml
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: openshell-odh-network-policy-e2e
  namespace: openshell # replace with the sandbox namespace
rules:
  - apiGroups: [""]
    resources: ["pods"]
    verbs: ["create", "get", "list", "watch", "patch", "delete"]
  - apiGroups: [""]
    resources: ["pods/exec"]
    verbs: ["create"]
  - apiGroups: ["networking.k8s.io"]
    resources: ["networkpolicies"]
    verbs: ["create", "get", "patch", "delete"]
  - apiGroups: [""]
    resources: ["services"]
    verbs: ["get"]
  - apiGroups: ["agents.x-k8s.io"]
    resources: ["sandboxes"]
    verbs: ["get", "list"]
```

Bind this Role to the identity that runs the tests. The harness also runs
`oc get --raw /apis/route.openshift.io/v1` to detect OpenShift, so that
identity needs `get` access to that API-discovery endpoint as well (for
example, a ClusterRole rule with
`nonResourceURLs: ["/apis/route.openshift.io", "/apis/route.openshift.io/*"]`
and `verbs: ["get"]`).

## Prerequisites

- An OpenShift cluster with ODH/RHOAI installed. The normal tier tasks deploy
  the selected runtime images and tear down each phase deployment.
- `oc` CLI authenticated to that cluster.
- Rust toolchain and `mise` installed.
- Python 3.11 or newer, `cargo-nextest`, and `xsltproc` installed for tiered
  runs and HTML reports.
- The local task builds `openshell-cli` when `OPENSHELL_BIN` is unset. Set
  `OPENSHELL_BIN` to use another CLI binary.

### The `KUBECONFIG` gotcha

This repo's `mise.toml` sets `KUBECONFIG = "{{config_root}}/kubeconfig"` for
every `mise run` task — a worktree-local file, deliberately isolated from
your personal `~/.kube/config`, so automated e2e/dev tasks (which create,
tear down, and mutate cluster state) never accidentally act on whatever
context you happen to have active elsewhere. This means:

- `mise run e2e:odh:*` always reads cluster credentials from
  `<repo_root>/kubeconfig`, regardless of your shell's own `$KUBECONFIG` or
  `~/.kube/config`.
- If you're targeting an existing cluster (rather than the local k3d dev
  flow, which populates this file automatically), populate it yourself once:

  ```bash
  umask 077
  oc --kubeconfig ~/.kube/config config view --minify --flatten > kubeconfig
  chmod 600 kubeconfig
  ```

  (`--kubeconfig ~/.kube/config` is explicit on purpose — if mise's shell
  hook has already exported `KUBECONFIG` for this directory, an unqualified
  `oc config view` would read from the very file you're trying to create.
  The `umask`/`chmod` keep the flattened cluster credentials — an mTLS
  client cert and key — from being created group/world-readable.)

## How to run

Run a complete gate with `mise run e2e:odh:<tier>`, where `<tier>` is
`smoke`, `tier1`, `tier2`, or `tier3`. Use `mise run e2e:odh:python`
for the shared Python lane by itself.

List the selected Rust cases without cluster access. For Tier 2, list both
phases.

```shell
odh/scripts/run-odh-test-tier.sh --list tier2 shared
odh/scripts/run-odh-test-tier.sh --list tier2 managed
```

To run one test against an existing gateway, select its CLI registration
and point `oc` at the gateway's cluster. Replace the gateway name and CLI
path with your local values.

```shell
export OPENSHELL_GATEWAY=my-registered-gateway
export OPENSHELL_BIN=/absolute/path/to/openshell
cargo nextest run --locked --manifest-path tests/suites/odh/Cargo.toml \
  --config-file "$PWD/.config/nextest.toml" \
  --tool-config-file "odh:$PWD/odh/scripts/nextest.toml" --profile e2e-odh \
  --no-tests fail -E 'test(=smoke::sandbox::test_create_delete)'
```

For selected upstream cases, use the exact name printed by the phase list.
Use `--manifest-path tests/suites/conformance/Cargo.toml` for conformance
or `--manifest-path tests/suites/features/Cargo.toml --package connect-ssh-supervision`
for SSH supervision on Linux. For an individual Tier 2 managed
case, set `OPENSHELL_E2E_GATEWAY_MODE=managed`. Image provenance also needs
`NAMESPACE`, `RELEASE`, and `ALLOWED_IMAGE_REGISTRY_PREFIXES`.

### Python gateway E2E

`e2e:odh:python` reuses the public ODH entrypoint: it deploys the shared
OpenShift gateway, imports the example provider profiles, runs upstream
`e2e/python`, and tears the deployment down. It writes the phase-scoped report
`e2e-odh-python-shared-python.xml` and merged `agent-ops_xunit.xml` plus HTML
companion in `results/`. `odh/python-gates.toml` contains the exact tests that cannot run
on the current OpenShift lane (host-only fixtures, unrestricted egress, the
missing Python workload image, and the pending upstream deletion-timeout
decision). It does not run the Rust image-provenance check. Gate entries are
collection-validated so an upstream rename cannot
silently leave a stale exclusion. The phase also fails when the JUnit report
shows no executed test case, so a suite that skips every collected case cannot
report success. The Python tests also run as part of the tier2 shared phase,
riding the same gateway deployment.

The public `mise` tasks that include the Python runner (`e2e:odh:python` and
`e2e:odh:tier2`) provision `odh:python-dev` first. If invoking
`odh/scripts/e2e-odh-entrypoint.sh` directly for one of those plan-backed
tiers, prepare that environment yourself with `mise run odh:python-dev`; this is
intentional so the entrypoint fails before deploying when the test interpreter
is unavailable.

Example, running the Smoke tier against a real cluster:

```bash
umask 077
oc --kubeconfig ~/.kube/config config view --minify --flatten > kubeconfig
chmod 600 kubeconfig
ALLOWED_IMAGE_REGISTRY_PREFIXES="quay.io/opendatahub/,ghcr.io/astral-sh/" \
  mise run e2e:odh:smoke
```

`ALLOWED_IMAGE_REGISTRY_PREFIXES` is required by the image provenance test.
Runtime images default to the installed operator CSV; `IMAGE_TAG` is only
needed for bare repository overrides or fallback images without Git metadata
— see [Runtime image selection](#runtime-image-selection). For RHOAI images, use
`registry.redhat.io/,ghcr.io/astral-sh/` instead. The shared entrypoint
generates a DNS-safe `OPENSHELL_E2E_RUN_ID` for each deployed invocation unless
you provide one. The namespace and Helm release default to `openshell` for
both shared and managed phases to preserve managed-test compatibility; gateway
registration and Route host remain run-scoped. Do not run ODH E2E invocations
concurrently against the same cluster. Set `NAMESPACE`, `RELEASE`,
`GATEWAY_NAME`, or `ROUTE_HOST` to preserve an exact custom value. Managed tests
currently require the default `openshell` namespace and release.
`OPENSHELL_GATEWAY` is set for phase commands so they target that invocation's
gateway. Shared and managed phases in a tier reuse the same run identity and run
sequentially, with teardown between phases. The shared deployment script applies
the OpenShift SCC and Route/TLS overlays for local and image runs, then layers
the ODH overrides: `IfNotPresent` pull policies and disabled unauthenticated
dev access. User RPCs use mTLS authentication at the application layer; TLS
still permits certificate-less sandbox clients using bearer JWTs. The deploy
preflight checks that a certificate-less `ListSandboxes` RPC is rejected;
health endpoints such as `/readyz` remain unauthenticated.
Set `OPENSHELL_E2E_RUN_ID` explicitly when you need a reproducible run-scoped
name; valid values are 1–24 lowercase DNS-safe letters, digits, or hyphens,
starting and ending with a letter or digit.
Set `OPENSHELL_E2E_DEPLOY_GATEWAY=0` only to attach to a compatible existing
gateway; this option works only for single-phase tiers.

### Managed-workspace SCC identity qualification

The managed phase of Tier 2 qualifies namespace identity
isolation on OpenShift. The Kubernetes driver creates managed namespaces
without copying gateway SCC annotations and waits for OpenShift to allocate
each namespace's own `openshift.io/sa.scc.uid-range`,
`openshift.io/sa.scc.supplemental-groups`, and `openshift.io/sa.scc.mcs`.
It resolves the sandbox UID and primary GID from that target namespace.
The qualification deployment must leave explicit sandbox UID/GID overrides unset.

The expected invariant is non-overlapping UID and group allocations between
two managed workspace namespaces. Sandbox container identities and running
workload identities must fall within their own namespace's allocations.
On enforcing OpenShift, actual workload and supervisor process MCS categories
must match their namespace allocation and differ between workspaces. Category
sets are compared dynamically; individual categories may overlap.

These tests create and clean up temporary workspaces, sandboxes, and their
managed namespaces. Cleanup waits for namespace deletion; access errors or a
two-minute timeout fail the test and leave fallback cleanup enabled.
They do not change SCCs, grants, or namespace allocations.
They require cluster-wide Sandbox reads for namespace discovery and reuse the
existing `oc` namespace-cleanup and node-debug permissions. Both tests skip outside
OpenShift or a managed phase; only the MCS test skips when SELinux is not
enforcing. Discovery, RBAC, malformed allocations, and missing process labels
are failures on an eligible environment.
The scenarios share the lifecycle serialization group and have a 15-minute
nextest timeout to allow cold starts and cleanup.
The phase runner exports `OPENSHELL_E2E_GATEWAY_MODE` from the resolved plan.
For a direct single-test invocation against an existing managed gateway, set
`OPENSHELL_E2E_GATEWAY_MODE=managed` explicitly.

### SELinux-enforcing OCP validation

Tier 1 includes the SELinux checks when it runs against an OpenShift cluster.
The tests expect an already-deployed, working gateway. The named preflight
checks `getenforce` on every Ready worker. Each audited SELinux scenario uses
`SelinuxAudit`, which self-skips outside OpenShift, records node-local cutoffs,
and queries `ausearch -m AVC -x` through `oc debug node … chroot /host` after
the scenario.
The audit covers the gateway and both supervisor executable paths, and the
supervisor test checks the stable `container_t` type without hard-coding pod
MCS categories.

The runner requires permission to create debug pods and access the host through
`chroot /host`. Deployment-specific Helm values and proxy fixtures are owned by
the environment that deploys the gateway; tier1 does not create them. The
custom egress control is intentionally outside SELinux scope; egress behavior
remains covered by the existing proxy tests, and this tier does not create a
SELinux-specific proxy fixture

The NetworkPolicy Tier 2 fixtures use the immutable
`registry.access.redhat.com/ubi9/python-311` digest defined in the test. To
substitute it, set `OPENSHELL_ODH_NETWORK_POLICY_FIXTURE_IMAGE` to a complete
lowercase SHA-256 image reference (for example,
`registry.example.com/team/python@sha256:<64-hex-digits>`). Tag-only overrides
are rejected, and the fixture Pods do not mount a service-account token.

### How tier phases run

The shared entrypoint reads the same tier plan locally and in the image.
It runs the selected ODH, conformance, and feature cases against each
phase's gateway. Tier 2 runs its shared phase with the Python lane, then deploys a
separate managed-mode gateway. Phase JUnit files are named
`e2e-odh-<tier>-<phase>.xml`; the entrypoint merges them into
`agent-ops_xunit.xml` with one `agent-ops` suite for Jenkins discovery and
`e2e-odh-<tier>.html` in `results/`.

### Image provenance runs in every nextest-backed tier

`smoke::image_provenance::test_sandbox_gateway_supervisor_images` runs in the
shared phase of every nextest-backed tier. An empty phase fails instead of passing
with an empty report.

## Image provenance verification

`smoke::image_provenance::test_sandbox_gateway_supervisor_images` creates a
sandbox, then verifies the images actually running on the cluster:

- **The gateway pod** and the **supervisor companion pod** (the supervisor
  runs as its own pod created by the Kubernetes driver; the rendered gateway
  config is recorded as secondary evidence).
- **The sandbox pod**, including its bootstrap container and ephemeral
  containers.
- When the deployment pins components by digest, each observed pod must run
  **exactly the requested immutable reference**: the pod spec's image matches
  the requested `repo@sha256:…`, and the resolved `imageID` contains an
  immutable digest. For a multi-arch manifest list, the `imageID` may
  identify the node's architecture-specific sub-manifest rather than the
  requested index digest.
- Workload and remaining images are checked against the
  `ALLOWED_IMAGE_REGISTRY_PREFIXES` allowlist, and no container may regress
  away from `imagePullPolicy: IfNotPresent`.

The verified references are written to `results/e2e-odh-runtime-images.json`
(next to the JUnit reports, honoring `OPENSHELL_E2E_RESULTS_DIR`), recording
for each source the requested image, the resolved runtime `imageID`, and the
gateway-configured images. Runtime image digests are required E2E evidence:
failure to persist the evidence fails the test.

```bash
ALLOWED_IMAGE_REGISTRY_PREFIXES="quay.io/opendatahub/,ghcr.io/astral-sh/" \
  cargo test --locked --manifest-path tests/suites/odh/Cargo.toml --test odh \
  -- smoke::image_provenance::test_sandbox_gateway_supervisor_images --exact
```

### Digest-pinning inputs

The deploy script accepts a digest for every component; the provenance test
verifies whichever are requested:

- `GATEWAY_IMAGE_DIGEST`, `SUPERVISOR_IMAGE_DIGEST`, and
  `SANDBOX_IMAGE_DIGEST` — pin the gateway, supervisor, and sandbox runtime
  images. Each may also be embedded inline in `GATEWAY_IMAGE`,
  `SUPERVISOR_IMAGE`, or `SANDBOX_IMAGE` as `repo@sha256:…`; an explicit
  `*_IMAGE_DIGEST` that conflicts with an inline digest fails the deployment
  before Helm runs.
- `WORKLOAD_IMAGE`, `WORKLOAD_IMAGE_TAG`, and `WORKLOAD_IMAGE_DIGEST` —
  optionally pin the default sandbox workload image. When unset, the
  deployment leaves the chart's default untouched (no `sandbox.image.*`
  values are set) and the workload is checked only against the registry
  allowlist.
- With no digest requested for a component, that component is checked only
  against the registry allowlist.

### Registry allowlist and pull policy

- `ALLOWED_IMAGE_REGISTRY_PREFIXES` (required, comma-separated, each prefix
  must end in `/`) — no default, since an empty list would silently approve
  any image. This should include every registry prefix your deployment
  legitimately pulls from:
  - `quay.io/opendatahub/` — the Quay deployment script's default repository
    namespace for the midstream gateway, supervisor, and sandbox runtime
    images.
  - `registry.redhat.io/` — RHOAI component images.
  - `nvcr.io/nvidia/base/` — the Helm chart's current default workload
    image (`server.sandboxImage`). Include the registry prefix for any
    other workload image selected by the deployment, e.g.
    `ghcr.io/astral-sh/` when the Python E2E workload fixture is used.

  A prefix without a trailing `/` is rejected outright, since it could
  otherwise match a lookalike host (e.g. `registry.redhat.io` would also
  match `registry.redhat.io.attacker.example/image`).
- For deployed runs, `NAMESPACE` and `RELEASE` default to `openshell` across
  shared and managed phases.
  `GATEWAY_NAME` and `ROUTE_HOST` are run-scoped. Explicit values are used
  exactly as supplied; do not run concurrent invocations against the same
  cluster while using the default namespace and release.
- The `imagePullPolicy: IfNotPresent` check applies to every container,
  including the sandbox pod's. The shared Quay deployment script sets the
  gateway, supervisor, and sandbox pull policies to `IfNotPresent`; manually
  attached gateways must use the same values.
- Requires the `oc` CLI in PATH with a kubeconfig targeting the cluster (same
  as the rest of this suite). When `OPENSHELL_E2E_KUBE_CONTEXT_ACTIVE` is set,
  all provenance queries use that context; otherwise they use the kubeconfig's
  current context.

## E2E container image

The Konflux `odh-openshell-e2e` image builds the OpenShell CLI and the
nextest archives `odh.tar.zst`, `conformance.tar.zst`, and `features.tar.zst`
from this checkout. It includes `cargo`,
`cargo-nextest`, `oc`, `kubectl`, Helm, Python 3.11, `xsltproc`, Git, and the SSH
client used by sandbox lifecycle tests.
See [the ODH image build overview](../deploy/konflux/e2e-odh/README.md)
for its build and runtime boundaries.
The image is built for x86_64 and aarch64 from pinned Cargo, RPM, and generic
artifacts. On Linux with Hermeto, `rpm`, and Podman installed, build it
locally with:

```shell
./deploy/konflux/build-local.sh e2e-odh
```

The local build tags the image as `odh-openshell-e2e`.

The image accepts `smoke`, `tier1`, `tier2`, `tier3`, or `python`
as its first argument; `smoke` is the default. The Shift-Left job mounts
cluster credentials and a writable report directory, then passes environment
variables through `--env-file`:

```shell
# Login to the cluster storing the kubeconfig file in the current folder
oc login --token=XXXXXX \
--server=https://api.example.com:443 \
--kubeconfig $PWD/kubeconfig

# Run the e2e tests
podman run --rm \
  --userns=keep-id --user 1001:1001 \
  -v /path/to/reports:/home/odh/openshell-e2e-odh/results:Z,U \
  -v /path/to/kubeconfig:/home/odh/openshell-e2e-odh/.kube/config:ro,Z \
  --env-file containerEnvFile \
  quay.io/opendatahub/odh-openshell-e2e:odh-stable smoke
```

Versioned RHOAI releases use `quay.io/opendatahub/odh-openshell-e2e:e2e-3.6`
(and matching branch tags). See [odh/e2e-images.md](e2e-images.md).

The image runs as UID/GID `1001:1001` and owns `/home/odh`, including the
OpenShell CLI configuration directory. Keep the pipeline's `--user` setting
at `1001:1001` so gateway registration and client mTLS material can be written.

The entrypoint assigns each invocation a DNS-safe run ID. The namespace and
release default to `openshell`
across both shared and managed phases; the gateway name and Route host are
run-scoped. Explicit `NAMESPACE`, `RELEASE`, `GATEWAY_NAME`, and `ROUTE_HOST`
values remain exact. Do not run concurrent invocations against the same cluster
with the default namespace and release. Concurrent invocations also need
separate `OPENSHELL_E2E_RESULTS_DIR` directories to keep their tier reports
isolated.
The entrypoint pins the phase CLI to that gateway, then deploys each declared
mode, runs that phase, and tears it down before starting the next phase; shared
and managed phases do not run in parallel. It calls teardown after deployment,
test, or signal failures, then continues to later phases after a test failure.
Managed mode creates the attachable `e2e-regcred` source Secret required by
managed image-pull Secret staging before installing the gateway.
The deploy script refuses to replace an existing namespace unless
`OPENSHELL_E2E_REPLACE_EXISTING=1` is set and the namespace has the
`openshell.nvidia.com/deployed-by=odh-e2e` label. Failed deployments are
cleaned up only when a state marker confirms this script created the
namespace. SIGTERM is forwarded through the phase runner before teardown.
Before a managed phase, the entrypoint snapshots namespaces labelled for the
test gateway. It removes only matching namespaces that were absent from that
snapshot, including after test failure or termination, before tearing down the
gateway namespace. This cleanup relies on the documented no-overlapping-runs constraint.
The kubeconfig must permit
namespace creation, Helm deployment, and the OpenShift operations used by
the tests. Set `OPENSHELL_E2E_DEPLOY_GATEWAY=0` only when a single-phase tier
uses an already deployed gateway configured for the CLI inside the container;
multi-phase tiers reject this option before cluster access.

The environment file must set `ALLOWED_IMAGE_REGISTRY_PREFIXES` for the
provenance test. Runtime image selection follows the same rules as local runs.
If cluster admission rewrites image registries, include the destination registry
prefixes in `ALLOWED_IMAGE_REGISTRY_PREFIXES` too. Include the test workload's
registry as well; the chart's current default uses `nvcr.io/nvidia/base/`.

By default, deployment uses the `quay.io/opendatahub/odh-openshell-*`
midstream repositories. Override `QUAY_NAMESPACE`, `GATEWAY_IMAGE`,
`SUPERVISOR_IMAGE`, or `SANDBOX_IMAGE` to test another repository. Bare
repositories inherit `IMAGE_TAG`; complete tagged or digest references do not
need it. In the test image, which has no Git branch metadata, set `IMAGE_TAG`
when using bare repositories. In a source checkout, an unset tag is derived
from the current branch (sanitized and truncated to 128 characters).
`GATEWAY_IMAGE_DIGEST`, `SUPERVISOR_IMAGE_DIGEST`, and
`SANDBOX_IMAGE_DIGEST` can pin components by digest. An inline
`repo@sha256:…` reference must agree with any explicit digest. The workload
can optionally be pinned with `WORKLOAD_IMAGE`, `WORKLOAD_IMAGE_TAG`, and
`WORKLOAD_IMAGE_DIGEST`. The provenance test verifies requested gateway,
supervisor, and sandbox runtime digests against running pods; it checks the
workload against the registry allowlist.

### Runtime image selection

Before deploying any phase, the shared entrypoint's `discover_e2e_images`
function detects RHOAI or ODH by listing operator ClusterServiceVersions
(CSVs) across namespaces. Discovery supports Bash 3.2 and later. After checking
the OLM API, it uses two `oc` calls: one jsonpath listing for
`namespace|name|phase|copiedFrom|reason`, then one fetch of the selected
CSV's deployment env vars and `spec.relatedImages`. It selects the single
`Succeeded` CSV named `rhods-operator.*` or `opendatahub-operator.*`,
ignoring OLM copies (`metadata.labels["olm.copiedFrom"]`) and
`status.reason == "Copied"`. It reads these environment variables from the
CSV's deployment containers, falling back to `spec.relatedImages` entries
when the env vars are absent:

| E2E override | CSV environment variable | relatedImages name |
|---|---|---|
| `GATEWAY_IMAGE` | `RELATED_IMAGE_ODH_OPENSHELL_GATEWAY_IMAGE` | `odh_openshell_gateway_image` |
| `SANDBOX_IMAGE` | `RELATED_IMAGE_ODH_OPENSHELL_SANDBOX_IMAGE` | `odh_openshell_sandbox_image` |
| `SUPERVISOR_IMAGE` | `RELATED_IMAGE_ODH_OPENSHELL_SUPERVISOR_IMAGE` | `odh_openshell_supervisor_image` |

Discovered references must be sha256-pinned
(`^[a-z0-9._/-]+@sha256:[0-9a-f]{64}$`) and must come from the expected
registry for the detected product:

- **RHOAI** (`rhods-operator.*`): `registry.redhat.io/rhoai/`
- **ODH** (`opendatahub-operator.*`): `quay.io/opendatahub/`

This registry allowlist prevents a rogue CSV from injecting images from an
unauthorized registry. The strict character class also rejects `,` and `=`,
preventing Helm `--set-string` injection.

Discovery preserves the full `registry/repository@sha256:...` references and
resolves them once for all phases in that invocation. It does not change the
CLI inside the test image. The kubeconfig must allow cluster API discovery
and listing `clusterserviceversions.operators.coreos.com` across namespaces.

Set any of the three override variables to replace that image; the remaining
images still come from the CSV. Setting all three bypasses CSV discovery,
including its permission requirements. For example, this environment file
replaces just the gateway:

```shell
GATEWAY_IMAGE=quay.io/my-team/odh-openshell-gateway:custom
ALLOWED_IMAGE_REGISTRY_PREFIXES=quay.io/my-team/,registry.redhat.io/,nvcr.io/nvidia/base/
```

Fully tagged or digest-pinned images need no `IMAGE_TAG`. Bare repositories
use `IMAGE_TAG`, falling back to a sanitized Git branch name when available.
`IMAGE_TAG` alone does not override CSV images. `GATEWAY_IMAGE_DIGEST` still
overrides the selected gateway digest.

If OLM is absent or no RHOAI/ODH operator CSV is installed, deployment keeps
the existing `quay.io/opendatahub/odh-openshell-*` defaults for unset images.
`QUAY_NAMESPACE` changes the namespace of those fallback repositories.
Query failures, multiple successful operator CSVs, or an installed operator
without a successful CSV stop the run before deployment. Missing, conflicting,
unpinned, or wrong-registry CSV images also stop the run unless that image
has an explicit override. `OPENSHELL_E2E_DEPLOY_GATEWAY=0` skips discovery.

Each discovery query has a 30-second request timeout. Transient API failures
(such as timeouts, throttling, and connection resets) receive up to three
attempts with 1-second and 2-second backoff. Authorization errors fail
immediately; exhausted retries stop the run before deployment.

Run the discovery and deployment contract tests without a cluster:

```shell
mise run test:odh-infra
```

The `ODH Infrastructure Contracts` workflow runs this task on Linux and macOS
for changes to the discovery and deployment scripts and their dependencies.
It checks the system Bash on each runner, including macOS Bash 3.2. To select
that shell locally, set `OPENSHELL_E2E_TEST_BASH=/bin/bash`.

`NAMESPACE`, `RELEASE`, `ROUTE_HOST`, and `GATEWAY_NAME` control the deployment
and are exact when set;
use distinct values across parallel invocations. The entrypoint exports
`OPENSHELL_E2E_RUN_ID` and the derived names so future Python test modes can
reuse the same invocation identity. The image writes
phase reports named `e2e-odh-<tier>-<phase>.xml`, then merges them into
`agent-ops_xunit.xml` and `e2e-odh-<tier>.html` in `results/`.
Missing phase reports become failure testcases, so Jenkins can show deployment
and preflight failures alongside results from completed phases. The task still
exits with the failure status.

Konflux automation creates the Tekton YAML files for the e2e image.

## Rebase guidance

Keep downstream test code in `tests/suites/odh`, phase wiring in
`odh/scripts`, and the ODH nextest profile in `odh/scripts/nextest.toml`.
After an upstream sync, list all five Rust phases to detect renamed
conformance tests. Review the Konflux Dockerfile and prefetch inputs when
suite dependencies change.
