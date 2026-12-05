//! Differential tests: every script in tests/scripts is run by flesh and
//! by dash, and their output and exit status must match. dash is the
//! reference because it is the de-facto /bin/sh that flesh aims to replace.

use std::path::Path;
use std::process::Command;

fn run(shell: &str, script: &Path) -> (String, i32) {
    run_with(shell, &[], script)
}

fn run_with(shell: &str, args: &[&str], script: &Path) -> (String, i32) {
    let out = Command::new(shell).args(args).arg(script).env("LC_ALL", "C").output().expect("run shell");
    (String::from_utf8_lossy(&out.stdout).into_owned(), out.status.code().unwrap_or(-1))
}

fn find_shell(name: &str) -> Option<std::path::PathBuf> {
    if let Ok(path) = std::env::var("PATH") {
        for dir in std::env::split_paths(&path) {
            let cand = dir.join(name);
            if cand.is_file() {
                return Some(cand);
            }
        }
    }
    ["/usr/local/bin", "/usr/bin", "/bin"]
        .into_iter()
        .map(|d| Path::new(d).join(name))
        .find(|p| p.is_file())
}

#[test]
fn scripts_match_dash() {
    let Some(dash) = find_shell("dash") else {
        eprintln!("dash not installed, skipping differential tests");
        return;
    };
    let dash = dash.to_string_lossy();
    let flesh = env!("CARGO_BIN_EXE_flesh");
    let dir = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/scripts");
    let mut scripts: Vec<_> = std::fs::read_dir(&dir).unwrap().map(|e| e.unwrap().path()).collect();
    scripts.sort();
    let mut failures = Vec::new();
    for s in &scripts {
        let expected = run(&dash, s);
        let got = run(flesh, s);
        if expected != got {
            failures.push(format!(
                "{}\n--- dash (status {})\n{}--- flesh (status {})\n{}",
                s.display(),
                expected.1,
                expected.0,
                got.1,
                got.0
            ));
        }
    }
    assert!(failures.is_empty(), "{} of {} scripts differ:\n\n{}", failures.len(), scripts.len(), failures.join("\n"));
}

/// Scripts in tests/bash use bash features: flesh runs them with --bash
/// and must agree with bash itself.
#[test]
fn bash_scripts_match_bash() {
    let Some(bash) = find_shell("bash") else {
        eprintln!("bash not installed, skipping");
        return;
    };
    let bash = bash.to_string_lossy();
    let flesh = env!("CARGO_BIN_EXE_flesh");
    let dir = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/bash");
    let mut scripts: Vec<_> = std::fs::read_dir(&dir).unwrap().map(|e| e.unwrap().path()).collect();
    scripts.sort();
    let mut failures = Vec::new();
    for s in &scripts {
        let expected = run(&bash, s);
        let got = run_with(flesh, &["--bash"], s);
        if expected != got {
            failures.push(format!("{}\n--- bash (status {})\n{}--- flesh (status {})\n{}", s.display(), expected.1, expected.0, got.1, got.0));
        }
    }
    assert!(failures.is_empty(), "{} of {} scripts differ:\n\n{}", failures.len(), scripts.len(), failures.join("\n"));
}

#[test]
fn autocd_changes_directory() {
    let flesh = env!("CARGO_BIN_EXE_flesh");
    for opt in ["set -o autocd", "shopt -s autocd"] {
        let out = Command::new(flesh)
            .args(["-c", &format!("{}; /tmp; pwd", opt)])
            .output()
            .expect("run flesh");
        assert!(out.status.success(), "{opt} failed");
        assert_eq!(String::from_utf8_lossy(&out.stdout).trim(), "/tmp");
    }
}
