//! Disposable process trees for the supervision experiment. Every branch
//! uses this test executable. There is no app, persistent service or registry.
use crate::host::Identity;
use std::fs;
use std::io::Read;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::time::{Duration, Instant};

fn spawn(root: &Path, role: &str, index: usize, fault: &str) -> Child {
    Command::new(std::env::current_exe().unwrap())
        .args(["--ignored", "--exact", "ownership::participant"])
        .env_clear()
        .env("TREE_ROOT", root)
        .env("TREE_ROLE", role)
        .env("TREE_INDEX", index.to_string())
        .env("TREE_FAULT", fault)
        .stdin(Stdio::piped())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
        .unwrap()
}

fn endpoint(root: &Path, role: &str, index: usize) -> PathBuf {
    root.join(format!("{index}-{role}"))
}

fn mark(root: &Path, role: &str, index: usize) {
    let id = Identity::read(std::process::id()).unwrap();
    fs::write(
        endpoint(root, role, index),
        serde_json::to_vec(&id).unwrap(),
    )
    .unwrap();
}

#[test]
#[ignore = "subprocess mode of compare_ownership"]
fn participant() {
    let Ok(root) = std::env::var("TREE_ROOT") else {
        return;
    };
    let root = Path::new(&root);
    let role = std::env::var("TREE_ROLE").unwrap();
    let index: usize = std::env::var("TREE_INDEX").unwrap().parse().unwrap();
    let fault = std::env::var("TREE_FAULT").unwrap();
    let mut owned = Vec::new();
    match role.as_str() {
        "service" => {
            owned.push(spawn(root, "app", 0, &fault));
            owned.push(spawn(root, "app", 1, &fault));
        }
        "direct" | "parent" => owned.push(spawn(root, "app", index, &fault)),
        "supervisor" => owned.push(spawn(root, "parent", index, &fault)),
        "app" => {
            if index == 0 && fault == "descendant" {
                owned.push(spawn(root, "descendant", 0, &fault));
            }
        }
        "descendant" => {
            mark(root, &role, index);
            let end = Instant::now() + Duration::from_secs(10);
            while !root.join("done").exists() && Instant::now() < end {
                std::thread::sleep(Duration::from_millis(10));
            }
            return;
        }
        _ => unreachable!(),
    }
    mark(root, &role, index);
    if role == "app" && index == 0 && fault == "suspended" {
        unsafe {
            libc::raise(libc::SIGSTOP);
        }
    }
    let _ = std::io::stdin().read(&mut [0]);
    for mut child in owned {
        if role == "app" {
            continue;
        } // Exercise a helper that can outlive the app.
        if role == "parent" {
            let _ = child.kill();
        } else {
            drop(child.stdin.take());
        }
        let _ = child.wait();
    }
}

fn observe(root: &Path, role: &str, index: usize) -> Identity {
    let path = endpoint(root, role, index);
    let end = Instant::now() + Duration::from_secs(4);
    loop {
        if let Ok(bytes) = fs::read(&path)
            && let Ok(id) = serde_json::from_slice(&bytes)
        {
            return id;
        }
        assert!(Instant::now() < end, "missing {role}");
        std::thread::sleep(Duration::from_millis(5));
    }
}

fn gone(process: &Identity, wait: Duration) -> bool {
    let end = Instant::now() + wait;
    while process.alive().unwrap() {
        if Instant::now() >= end {
            return false;
        }
        std::thread::sleep(Duration::from_millis(5));
    }
    true
}

#[test]
fn compare_ownership() {
    for role in ["direct", "service", "supervisor"] {
        for fault in ["active", "suspended", "descendant"] {
            let temp = tempfile::tempdir().unwrap();
            let root = temp.path();
            let mut controller = spawn(root, role, 0, fault);
            let mut sibling = (role != "service").then(|| spawn(root, role, 1, fault));
            let first = observe(root, "app", 0);
            let second = observe(root, "app", 1);
            let helper = (fault == "descendant").then(|| observe(root, "descendant", 0));
            let parent = (role == "supervisor").then(|| observe(root, "parent", 0));
            std::thread::sleep(Duration::from_millis(60));
            controller.kill().unwrap();
            controller.wait().unwrap();
            let stranded = !gone(&first, Duration::from_millis(750));
            let sibling_lost = gone(&second, Duration::from_millis(200));
            let helper_alive = helper.as_ref().is_some_and(|id| id.alive().unwrap());
            // Independent cleanup of every deliberately stranded test process.
            fs::write(root.join("done"), []).unwrap();
            if stranded {
                first
                    .stop_orphan(&[std::env::current_exe().unwrap()])
                    .unwrap();
            }
            if let Some(other) = &mut sibling {
                drop(other.stdin.take());
                other.wait().unwrap();
            }
            for id in [&first, &second]
                .into_iter()
                .chain(parent.iter())
                .chain(helper.iter())
            {
                assert!(gone(id, Duration::from_secs(2)), "test left a child behind");
            }
            eprintln!(
                "{role} {fault} stranded={stranded} sibling_lost={sibling_lost} helper_alive={helper_alive}"
            );
            assert_eq!(stranded, fault == "suspended" && role != "supervisor");
            assert_eq!(sibling_lost, role == "service");
            assert_eq!(helper_alive, fault == "descendant");
        }
    }
}
