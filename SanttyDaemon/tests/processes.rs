use std::process::Command;

fn run(test: &str) {
    let run = Command::new("python3")
        .args(["-B", test, env!("CARGO_BIN_EXE_santtyd")])
        .current_dir(concat!(env!("CARGO_MANIFEST_DIR"), "/tests"))
        .env_remove("PYTHONOPTIMIZE")
        .status()
        .expect("python3");
    assert!(run.success(), "{test} failed");
}

#[test]
fn provider_models() {
    run("models.py")
}
#[test]
fn runtime_lifecycle() {
    run("runtime.py")
}
#[test]
fn interactive_providers() {
    run("interactions.py")
}
#[test]
fn git_status_and_commits() {
    run("git_workflow.py")
}
#[test]
fn git_writers_and_remotes() {
    run("git_writers.py")
}
#[test]
fn turn_net_changes() {
    run("turn_changes.py")
}
#[test]
fn managed_skills_plans_and_token_usage() {
    run("usage.py")
}
#[test]
fn hermes_acp() {
    run("hermes.py")
}
