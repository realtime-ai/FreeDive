//! Reads commands, owns the one connection to a phone, writes events.

use std::path::Path;
use std::time::Duration;

use mirror_input::{
    ControlSession, DeviceWatcher, InputError, InputHandle, Platform, TouchPhase, Trust,
};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::sync::mpsc::{self, UnboundedReceiver, UnboundedSender};
use tokio::time::sleep;

use crate::gesture;
use crate::protocol::{AgentAction, AgentError, Command, Event, SetupStep};

const KEY_PAUSE: Duration = Duration::from_millis(25);
const LONGEST_KEY_RUN: u16 = 100;

/// Until stdin closes. Then every finger and key is lifted before this returns.
pub async fn run(simulated: bool) -> i32 {
    let (events, outbox) = mpsc::unbounded_channel();
    let writer = tokio::spawn(write(outbox));
    let _ = events.send(Event::Hello {
        version: env!("CARGO_PKG_VERSION"),
        simulated,
    });
    let watcher = tokio::spawn(watch(simulated, events.clone()));

    let mut desk = Desk::new(simulated, events.clone());
    let mut lines = BufReader::new(tokio::io::stdin()).lines();
    let code = loop {
        match lines.next_line().await {
            Ok(Some(line)) if line.trim().is_empty() => {}
            Ok(Some(line)) => match serde_json::from_str(&line) {
                Ok(command) => desk.handle(command).await,
                // Only what is wrong with it: the line itself may hold what the person typed.
                Err(error) => desk.tell(Event::BadCommand {
                    detail: format!("{:?} at column {}", error.classify(), error.column()),
                }),
            },
            Ok(None) => break 0,
            Err(_) => break 1,
        }
    };
    desk.disconnect().await;
    watcher.abort();
    drop((desk, events));
    // Setup steps that still run hold a sender too, so do not wait for the last one.
    let _ = tokio::time::timeout(Duration::from_millis(500), writer).await;
    code
}

async fn write(mut outbox: UnboundedReceiver<Event>) {
    let mut stdout = tokio::io::stdout();
    while let Some(event) = outbox.recv().await {
        let Ok(mut line) = serde_json::to_vec(&event) else {
            continue;
        };
        line.push(b'\n');
        if stdout.write_all(&line).await.is_err() || stdout.flush().await.is_err() {
            return;
        }
    }
}

async fn watch(simulated: bool, events: UnboundedSender<Event>) {
    let mut list = match simulated {
        true => DeviceWatcher::simulated(Platform::Ios),
        false => DeviceWatcher::spawn(),
    };
    while list.changed().await.is_ok() {
        let mut devices = list.borrow_and_update().clone();
        devices.retain(|device| device.platform == Platform::Ios);
        if events.send(Event::Devices { devices }).is_err() {
            return;
        }
    }
}

struct Agent {
    grant: u64,
    work: UnboundedSender<(u64, AgentAction)>,
}

struct Desk {
    simulated: bool,
    events: UnboundedSender<Event>,
    session: Option<ControlSession>,
    frame: Option<(u32, u32)>,
    agent: Option<Agent>,
}

impl Desk {
    fn new(simulated: bool, events: UnboundedSender<Event>) -> Self {
        Self {
            simulated,
            events,
            session: None,
            frame: None,
            agent: None,
        }
    }

    fn tell(&self, event: Event) {
        let _ = self.events.send(event);
    }

    fn input(&self) -> Option<InputHandle> {
        self.session.as_ref().map(ControlSession::input)
    }

    async fn disconnect(&mut self) {
        self.agent = None;
        if let Some(session) = self.session.take() {
            session.close().await;
        }
    }

    async fn handle(&mut self, command: Command) {
        match command {
            Command::Connect { id, session } => self.connect(id, session).await,
            Command::Disconnect => self.disconnect().await,
            Command::Frame { width, height } => {
                self.frame = Some((width, height));
                if let Some(input) = self.input() {
                    input.set_frame(width, height);
                }
            }
            Command::Pair { id } => {
                let events = self.events.clone();
                tokio::spawn(async move {
                    let trust = mirror_input::pair(&id).await;
                    let ok = trust == Trust::Trusted;
                    let step = SetupStep::Pair;
                    let _ = events.send(Event::Setup {
                        step,
                        ok,
                        error: None,
                        trust: Some(trust),
                    });
                });
            }
            Command::RevealDeveloperMode { id } => {
                self.set_up(SetupStep::RevealDeveloperMode, async move {
                    mirror_input::reveal_developer_mode(&id).await
                });
            }
            Command::InstallImage { id, dir, replace } => {
                // The connection holds the lock of this phone.
                self.disconnect().await;
                self.set_up(SetupStep::InstallImage, async move {
                    mirror_input::install_image(&id, Path::new(&dir), replace).await
                });
            }
            Command::Touch { phase, x, y } => {
                if let Some(input) = self.input() {
                    input.touch(phase, x, y);
                }
            }
            Command::Key { usage, down } => {
                if let Some(input) = self.input() {
                    input.key(usage, down);
                }
            }
            Command::Button { button } => {
                if let Some(input) = self.input() {
                    input.button(button);
                }
            }
            Command::Text { text } => {
                if let Some(input) = self.input() {
                    input.text(text);
                }
            }
            Command::Grant => self.grant(),
            Command::Revoke => {
                self.agent = None;
                if let Some(input) = self.input() {
                    input.revoke_agent();
                }
            }
            Command::Agent { seq, grant, action } => {
                let agent = self.agent.as_ref().filter(|agent| agent.grant == grant);
                let sent = agent.is_some_and(|agent| agent.work.send((seq, action)).is_ok());
                if !sent {
                    self.tell(result(seq, Err(InputError::Revoked)));
                }
            }
        }
    }

    async fn connect(&mut self, id: String, number: u64) {
        self.disconnect().await;
        let (sender, mut inbox) = mpsc::unbounded_channel();
        let session = match self.simulated {
            true => ControlSession::simulated(sender),
            false => ControlSession::open(id, sender),
        };
        if let Some((width, height)) = self.frame {
            session.input().set_frame(width, height);
        }
        self.session = Some(session);
        let events = self.events.clone();
        tokio::spawn(async move {
            while let Some(event) = inbox.recv().await {
                if let Some(event) = Event::control(number, event) {
                    let _ = events.send(event);
                }
            }
        });
    }

    fn set_up(
        &self,
        step: SetupStep,
        work: impl Future<Output = Result<(), mirror_input::SetupError>> + Send + 'static,
    ) {
        let events = self.events.clone();
        tokio::spawn(async move {
            let error = work.await.err();
            let _ = events.send(Event::Setup {
                step,
                ok: error.is_none(),
                error,
                trust: None,
            });
        });
    }

    /// Each grant gets a worker of its own, which ends with it.
    fn grant(&mut self) {
        let Some(input) = self.input().map(|input| input.grant_agent()) else {
            return;
        };
        let Some(grant) = input.grant() else { return };
        let (work, mut inbox) = mpsc::unbounded_channel();
        let events = self.events.clone();
        tokio::spawn(async move {
            while let Some((seq, action)) = inbox.recv().await {
                let _ = events.send(result(seq, perform(&input, action).await));
            }
        });
        self.agent = Some(Agent { grant, work });
        self.tell(Event::Granted { grant });
    }
}

fn result(seq: u64, outcome: Result<(), InputError>) -> Event {
    let (error, detail) = match &outcome {
        Ok(()) => (None, None),
        Err(InputError::Revoked) => (Some(AgentError::Revoked), None),
        Err(why @ InputError::Refused(_)) => (Some(AgentError::Refused), Some(why.to_string())),
        Err(why) => (Some(AgentError::Failed), Some(why.to_string())),
    };
    Event::AgentResult {
        seq,
        ok: outcome.is_ok(),
        error,
        detail,
    }
}

/// The handle belongs to one grant: once the person took over, every call fails and nothing more
/// reaches the phone.
async fn perform(input: &InputHandle, action: AgentAction) -> Result<(), InputError> {
    if let Some(steps) = gesture::steps(&action) {
        for step in steps {
            sleep(step.after).await;
            if let Err(error) = input.agent_touch(step.phase, step.x, step.y).await {
                if step.phase != TouchPhase::Down {
                    input.agent_lets_go();
                }
                return Err(error);
            }
        }
        return Ok(());
    }
    match action {
        AgentAction::Key { usage, times } => {
            for _ in 0..times.clamp(1, LONGEST_KEY_RUN) {
                input.agent_key(usage).await?;
                sleep(KEY_PAUSE).await;
            }
            Ok(())
        }
        AgentAction::Button { button } => input.agent_button(button).await,
        AgentAction::Text { text } => input.agent_text(text).await,
        // `gesture::steps` has the others.
        _ => Err(InputError::Refused("not an action")),
    }
}
