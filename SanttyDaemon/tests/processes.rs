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
fn runtime_lifecycle() {
    run("runtime.py")
}
#[test]
fn interactive_providers() {
    run("interactions.py")
}
