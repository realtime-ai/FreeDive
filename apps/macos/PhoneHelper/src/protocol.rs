//! The messages between the Mac app and this process. Points are 0..=1 of the visible picture.

use mirror_input::{
    Button, ControlEvent, DeviceSummary, SetupError, TouchPhase, Trust, Unavailable,
};
use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, PartialEq, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum Command {
    /// Opens the touch channel. `session` comes back in every `control` event, so that a late one
    /// of an earlier connection can be told apart.
    Connect {
        id: String,
        session: u64,
    },
    Disconnect,
    Pair {
        id: String,
    },
    RevealDeveloperMode {
        id: String,
    },
    /// `dir` has the layout of Xcode's `Restore` folder.
    InstallImage {
        id: String,
        dir: String,
        replace: bool,
    },
    /// Size of the visible picture in pixels. Tells portrait from landscape.
    Frame {
        width: u32,
        height: u32,
    },

    // The person.
    Touch {
        phase: TouchPhase,
        x: f64,
        y: f64,
    },
    Key {
        usage: u16,
        down: bool,
    },
    Button {
        button: Button,
    },
    Text {
        text: String,
    },

    // The agent. It may act only under the newest grant, and any input of the person ends that.
    Grant,
    Revoke,
    Agent {
        seq: u64,
        grant: u64,
        action: AgentAction,
    },
}

#[derive(Debug, Clone, PartialEq, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum AgentAction {
    Tap {
        x: f64,
        y: f64,
    },
    DoubleTap {
        x: f64,
        y: f64,
    },
    LongPress {
        x: f64,
        y: f64,
    },
    Swipe {
        from: [f64; 2],
        to: [f64; 2],
        ms: u64,
    },
    /// Press and release, `times` in a row.
    Key {
        usage: u16,
        #[serde(default = "once")]
        times: u16,
    },
    Button {
        button: Button,
    },
    Text {
        text: String,
    },
    /// Directly launches an installed app by display name or bundle ID via CoreDevice.
    OpenApp {
        name: String,
    },
}

fn once() -> u16 {
    1
}

#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum Event {
    Hello {
        version: &'static str,
        simulated: bool,
    },
    /// The full list on every change.
    Devices {
        devices: Vec<DeviceSummary>,
    },
    Control {
        session: u64,
        state: ControlState,
        #[serde(skip_serializing_if = "Option::is_none")]
        reason: Option<Unavailable>,
        /// For the log. Never contains the UDID.
        #[serde(skip_serializing_if = "Option::is_none")]
        detail: Option<String>,
    },
    Granted {
        grant: u64,
    },
    /// The person took over from the agent.
    Revoked {
        grant: u64,
    },
    AgentResult {
        seq: u64,
        ok: bool,
        #[serde(skip_serializing_if = "Option::is_none")]
        error: Option<AgentError>,
        #[serde(skip_serializing_if = "Option::is_none")]
        detail: Option<String>,
    },
    Setup {
        step: SetupStep,
        ok: bool,
        #[serde(skip_serializing_if = "Option::is_none")]
        error: Option<SetupError>,
        #[serde(skip_serializing_if = "Option::is_none")]
        trust: Option<Trust>,
    },
    /// A line that could not be read. The connection goes on.
    BadCommand {
        detail: String,
    },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum ControlState {
    Connecting,
    Ready,
    Unavailable,
    Closed,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum AgentError {
    /// The person took over, or the grant is not the newest one.
    Revoked,
    /// Nothing was sent to the phone.
    Refused,
    /// The connection is gone or broke.
    Failed,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum SetupStep {
    Pair,
    RevealDeveloperMode,
    InstallImage,
}

impl Event {
    pub fn control(session: u64, event: ControlEvent) -> Option<Self> {
        let state = |state, reason, detail| {
            Some(Self::Control {
                session,
                state,
                reason,
                detail,
            })
        };
        match event {
            ControlEvent::Connecting => state(ControlState::Connecting, None, None),
            ControlEvent::Ready => state(ControlState::Ready, None, None),
            ControlEvent::Unavailable(reason, detail) => {
                state(ControlState::Unavailable, Some(reason), Some(detail))
            }
            ControlEvent::Closed => state(ControlState::Closed, None, None),
            ControlEvent::AgentRevoked(grant) => Some(Self::Revoked { grant }),
            // Android only.
            ControlEvent::PasteRefused => None,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn read(line: &str) -> Command {
        serde_json::from_str(line).unwrap()
    }

    /// The Swift side writes and reads exactly these. PhoneProtocolTests.swift has the same lines.
    #[test]
    fn commands_have_the_documented_form() {
        assert_eq!(
            read(r#"{"type":"connect","id":"u","session":3}"#),
            Command::Connect {
                id: "u".into(),
                session: 3
            }
        );
        assert_eq!(
            read(r#"{"type":"touch","phase":"down","x":0.5,"y":0.25}"#),
            Command::Touch {
                phase: TouchPhase::Down,
                x: 0.5,
                y: 0.25
            }
        );
        assert_eq!(
            read(r#"{"type":"button","button":"app_switcher"}"#),
            Command::Button {
                button: Button::AppSwitcher
            }
        );
        assert_eq!(
            read(
                r#"{"type":"agent","seq":7,"grant":2,"action":{"kind":"swipe","from":[0.5,0.7],"to":[0.5,0.3],"ms":300}}"#
            ),
            Command::Agent {
                seq: 7,
                grant: 2,
                action: AgentAction::Swipe {
                    from: [0.5, 0.7],
                    to: [0.5, 0.3],
                    ms: 300
                },
            }
        );
        assert_eq!(
            read(r#"{"type":"agent","seq":8,"grant":2,"action":{"kind":"key","usage":40}}"#),
            Command::Agent {
                seq: 8,
                grant: 2,
                action: AgentAction::Key {
                    usage: 40,
                    times: 1
                }
            }
        );
        assert_eq!(
            read(r#"{"type":"agent","seq":9,"grant":2,"action":{"kind":"open_app","name":"微信"}}"#),
            Command::Agent {
                seq: 9,
                grant: 2,
                action: AgentAction::OpenApp {
                    name: "微信".into()
                }
            }
        );
    }

    #[test]
    fn events_have_the_documented_form() {
        let why = ControlEvent::Unavailable(Unavailable::DeveloperModeOff, "off".into());
        let cases = [
            (
                Event::control(3, why).unwrap(),
                r#"{"type":"control","session":3,"state":"unavailable","reason":"developer_mode_off","detail":"off"}"#,
            ),
            (
                Event::control(3, ControlEvent::Ready).unwrap(),
                r#"{"type":"control","session":3,"state":"ready"}"#,
            ),
            (
                Event::AgentResult {
                    seq: 7,
                    ok: false,
                    error: Some(AgentError::Revoked),
                    detail: None,
                },
                r#"{"type":"agent_result","seq":7,"ok":false,"error":"revoked"}"#,
            ),
            (
                Event::Setup {
                    step: SetupStep::Pair,
                    ok: false,
                    error: None,
                    trust: Some(Trust::Denied),
                },
                r#"{"type":"setup","step":"pair","ok":false,"trust":"denied"}"#,
            ),
        ];
        for (event, line) in cases {
            assert_eq!(serde_json::to_string(&event).unwrap(), line);
        }
    }
}
