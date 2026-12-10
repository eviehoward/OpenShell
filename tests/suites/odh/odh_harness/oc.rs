// SPDX-License-Identifier: Apache-2.0

//! OpenShift cluster queries for image provenance.

use std::time::Duration;

use serde_json::Value;

pub fn oc_command() -> tokio::process::Command {
    let mut command = tokio::process::Command::new("oc");
    command.kill_on_drop(true);
    if let Ok(context) = std::env::var("OPENSHELL_E2E_KUBE_CONTEXT_ACTIVE")
        && !context.is_empty()
    {
        command.args(["--context", &context]);
    }
    command
}

pub async fn oc_json(args: &[&str]) -> Value {
    let output = tokio::time::timeout(Duration::from_secs(30), oc_command().args(args).output())
        .await
        .expect("oc JSON query timed out")
        .expect("failed to run oc");
    assert!(
        output.status.success(),
        "oc JSON query failed ({})",
        output.status
    );
    serde_json::from_slice(&output.stdout).expect("oc JSON query returned invalid JSON")
}
