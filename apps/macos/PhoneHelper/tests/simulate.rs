//! The real process with a simulated phone, driven over its stdio as the Mac app does.

use std::process::Stdio;
use std::time::Duration;

use serde_json::{Value, json};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader, Lines};
use tokio::process::{Child, ChildStdin, ChildStdout, Command};
use tokio::time::timeout;

struct Helper {
    child: Child,
    stdin: ChildStdin,
    lines: Lines<BufReader<ChildStdout>>,
}

impl Helper {
    fn start() -> Self {
        let mut child = Command::new(env!("CARGO_BIN_EXE_ohmydive-phone"))
            .arg("--simulate")
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .kill_on_drop(true)
            .spawn()
            .unwrap();
        let stdin = child.stdin.take().unwrap();
        let lines = BufReader::new(child.stdout.take().unwrap()).lines();
        Self {
            child,
            stdin,
            lines,
        }
    }

    async fn send(&mut self, command: Value) {
        self.stdin
            .write_all(format!("{command}\n").as_bytes())
            .await
            .unwrap();
    }

    /// Skips what is not asked for.
    async fn wait(&mut self, is_it: impl Fn(&Value) -> bool) -> Value {
        timeout(Duration::from_secs(10), async {
            loop {
                let line = self
                    .lines
                    .next_line()
                    .await
                    .unwrap()
                    .expect("the helper ended");
                let event = serde_json::from_str(&line).unwrap();
                if is_it(&event) {
                    return event;
                }
            }
        })
        .await
        .expect("no such event")
    }

    async fn ready() -> Self {
        let mut helper = Self::start();
        helper
            .send(json!({"type": "frame", "width": 1284, "height": 2778}))
            .await;
        helper
            .send(json!({"type": "connect", "id": "demo-iphone", "session": 1}))
            .await;
        helper
            .wait(|e| e["type"] == "control" && e["state"] == "ready")
            .await;
        helper
    }

    async fn grant(&mut self) -> u64 {
        self.send(json!({"type": "grant"})).await;
        self.wait(|e| e["type"] == "granted").await["grant"]
            .as_u64()
            .unwrap()
    }

    async fn agent(&mut self, seq: u64, grant: u64, action: Value) {
        self.send(json!({"type": "agent", "seq": seq, "grant": grant, "action": action}))
            .await;
    }

    async fn result(&mut self, seq: u64) -> Value {
        self.wait(|e| e["type"] == "agent_result" && e["seq"] == seq)
            .await
    }
}

#[tokio::test]
async fn says_hello_and_lists_the_phone() {
    let mut helper = Helper::start();
    let hello = helper.wait(|_| true).await;
    assert_eq!(
        (&hello["type"], &hello["simulated"]),
        (&json!("hello"), &json!(true))
    );
    let list = helper.wait(|e| e["type"] == "devices").await;
    assert_eq!(list["devices"][0]["platform"], "ios");
    assert_eq!(list["devices"][0]["trust"], "trusted");
}

#[tokio::test]
async fn the_agent_acts_under_a_grant() {
    let mut helper = Helper::ready().await;
    let grant = helper.grant().await;
    let actions = [
        json!({"kind": "tap", "x": 0.5, "y": 0.5}),
        json!({"kind": "swipe", "from": [0.5, 0.7], "to": [0.5, 0.3], "ms": 200}),
        json!({"kind": "text", "text": "你好"}),
        json!({"kind": "key", "usage": 0x2A, "times": 3}),
        json!({"kind": "button", "button": "home"}),
        json!({"kind": "open_app", "name": "Settings"}),
        json!({"kind": "open_app", "name": "com.example.demo"}),
    ];
    for (seq, action) in (0..).zip(actions) {
        helper.agent(seq, grant, action.clone()).await;
        assert_eq!(helper.result(seq).await["ok"], true, "{action}");
    }
    // Unknown app returns `refused` so Swift cleanly falls back to Spotlight.
    helper
        .agent(99, grant, json!({"kind": "open_app", "name": "NoSuchAppXYZ"}))
        .await;
    assert_eq!(helper.result(99).await["error"], "refused");
}

#[tokio::test]
async fn without_a_grant_nothing_happens() {
    let mut helper = Helper::ready().await;
    helper
        .agent(1, 1, json!({"kind": "tap", "x": 0.5, "y": 0.5}))
        .await;
    assert_eq!(helper.result(1).await["error"], "revoked");
}

/// The first click of the person ends a gesture half way and everything that waits behind it.
#[tokio::test]
async fn the_person_takes_over_at_once() {
    let mut helper = Helper::ready().await;
    let grant = helper.grant().await;
    helper
        .agent(
            1,
            grant,
            json!({"kind": "swipe", "from": [0.5, 0.8], "to": [0.5, 0.2], "ms": 3000}),
        )
        .await;
    helper
        .agent(2, grant, json!({"kind": "tap", "x": 0.5, "y": 0.5}))
        .await;
    tokio::time::sleep(Duration::from_millis(200)).await;
    helper
        .send(json!({"type": "touch", "phase": "down", "x": 0.3, "y": 0.3}))
        .await;
    helper
        .send(json!({"type": "touch", "phase": "up", "x": 0.3, "y": 0.3}))
        .await;

    assert_eq!(
        helper.wait(|e| e["type"] == "revoked").await["grant"],
        grant
    );
    assert_eq!(helper.result(1).await["error"], "revoked");
    assert_eq!(helper.result(2).await["error"], "revoked");

    let next = helper.grant().await;
    assert_ne!(next, grant);
    helper
        .agent(3, grant, json!({"kind": "tap", "x": 0.5, "y": 0.5}))
        .await;
    assert_eq!(
        helper.result(3).await["error"],
        "revoked",
        "the old grant stays dead"
    );
    helper
        .agent(4, next, json!({"kind": "tap", "x": 0.5, "y": 0.5}))
        .await;
    assert_eq!(helper.result(4).await["ok"], true);
}

#[tokio::test]
async fn a_point_outside_the_picture_is_refused() {
    let mut helper = Helper::ready().await;
    let grant = helper.grant().await;
    helper
        .agent(1, grant, json!({"kind": "tap", "x": 1.5, "y": 0.5}))
        .await;
    assert_eq!(helper.result(1).await["error"], "refused");
}

#[tokio::test]
async fn a_bad_line_is_reported_without_its_text_and_the_rest_goes_on() {
    let mut helper = Helper::start();
    helper
        .stdin
        .write_all(b"{\"type\":\"text\",\"text\":\"my secret\"\n")
        .await
        .unwrap();
    let bad = helper.wait(|e| e["type"] == "bad_command").await;
    assert!(!bad.to_string().contains("secret"));
    helper
        .send(json!({"type": "connect", "id": "demo-iphone", "session": 9}))
        .await;
    assert_eq!(helper.wait(|e| e["state"] == "ready").await["session"], 9);
}

#[tokio::test]
async fn ends_when_the_app_goes_away() {
    let Helper {
        mut child,
        stdin,
        lines: _lines,
    } = Helper::ready().await;
    drop(stdin);
    let status = timeout(Duration::from_secs(5), child.wait())
        .await
        .unwrap()
        .unwrap();
    assert!(status.success());
}
