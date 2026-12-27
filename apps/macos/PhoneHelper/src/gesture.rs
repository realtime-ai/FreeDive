//! What the agent's finger does over time. A phone tells a tap, a long press and a swipe apart by
//! their timing, so it is decided here and not by when the messages of the app arrive.

use std::time::Duration;

use mirror_input::TouchPhase;

use crate::protocol::AgentAction;

/// About one report for every frame of the phone.
const STEP_MS: u64 = 16;
/// iOS reliably registers a clean tap at 40 ms (down from 70 ms).
const TAP_MS: u64 = 40;
const DOUBLE_TAP_GAP_MS: u64 = 65;
/// iOS takes 500 ms for a long press. Some apps wait a little longer.
const LONG_PRESS_MS: u64 = 750;
const SWIPE_MS: std::ops::RangeInclusive<u64> = 80..=3000;

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Step {
    /// Since the step before.
    pub after: Duration,
    pub phase: TouchPhase,
    pub x: f64,
    pub y: f64,
}

/// `None` for an action without a finger.
pub fn steps(action: &AgentAction) -> Option<Vec<Step>> {
    Some(match *action {
        AgentAction::Tap { x, y } => press(0, TAP_MS, x, y).into(),
        AgentAction::DoubleTap { x, y } => {
            let mut steps = Vec::from(press(0, TAP_MS, x, y));
            steps.extend(press(DOUBLE_TAP_GAP_MS, TAP_MS, x, y));
            steps
        }
        AgentAction::LongPress { x, y } => press(0, LONG_PRESS_MS, x, y).into(),
        AgentAction::Swipe { from, to, ms } => swipe(from, to, ms),
        _ => return None,
    })
}

fn step(after: u64, phase: TouchPhase, x: f64, y: f64) -> Step {
    Step {
        after: Duration::from_millis(after),
        phase,
        x,
        y,
    }
}

fn press(after: u64, hold: u64, x: f64, y: f64) -> [Step; 2] {
    [
        step(after, TouchPhase::Down, x, y),
        step(hold, TouchPhase::Up, x, y),
    ]
}

fn swipe(from: [f64; 2], to: [f64; 2], ms: u64) -> Vec<Step> {
    let ms = ms.clamp(*SWIPE_MS.start(), *SWIPE_MS.end());
    let count = ms / STEP_MS;
    let at = |n: u64| {
        let t = n as f64 / count as f64;
        // Slows down towards the end, so that a list stops near the finger instead of flying on.
        let eased = 1.0 - (1.0 - t) * (1.0 - t);
        [0, 1].map(|axis| from[axis] * (1.0 - eased) + to[axis] * eased)
    };
    let mut steps = vec![step(0, TouchPhase::Down, from[0], from[1])];
    steps.extend((1..=count).map(|n| {
        let [x, y] = at(n);
        step(STEP_MS, TouchPhase::Move, x, y)
    }));
    steps.push(step(STEP_MS, TouchPhase::Up, to[0], to[1]));
    steps
}

#[cfg(test)]
mod tests {
    use super::*;

    fn total(steps: &[Step]) -> u128 {
        steps.iter().map(|step| step.after.as_millis()).sum()
    }

    #[test]
    fn a_tap_is_short_and_a_long_press_is_long() {
        let tap = steps(&AgentAction::Tap { x: 0.1, y: 0.2 }).unwrap();
        assert_eq!(tap.len(), 2);
        assert!(total(&tap) < 200);
        let long = steps(&AgentAction::LongPress { x: 0.1, y: 0.2 }).unwrap();
        assert!(total(&long) > 500);
    }

    #[test]
    fn a_double_tap_is_two_whole_taps() {
        let phases: Vec<_> = steps(&AgentAction::DoubleTap { x: 0.1, y: 0.2 })
            .unwrap()
            .iter()
            .map(|step| step.phase)
            .collect();
        use TouchPhase::*;
        assert_eq!(phases, [Down, Up, Down, Up]);
    }

    #[test]
    fn a_swipe_goes_from_start_to_end_without_leaving_the_way() {
        let (from, to) = ([0.5, 0.8], [0.5, 0.2]);
        let steps = steps(&AgentAction::Swipe { from, to, ms: 320 }).unwrap();
        assert_eq!((steps[0].phase, steps[0].y), (TouchPhase::Down, 0.8));
        let last = steps.last().unwrap();
        assert_eq!((last.phase, last.y), (TouchPhase::Up, 0.2));
        assert!(steps.windows(2).all(|pair| pair[1].y <= pair[0].y));
        assert!((300..=360).contains(&total(&steps)));
    }

    #[test]
    fn the_time_of_a_swipe_is_bounded() {
        for ms in [0, u64::MAX] {
            let swipe = AgentAction::Swipe {
                from: [0.0; 2],
                to: [1.0; 2],
                ms,
            };
            assert!((80..=3100).contains(&total(&steps(&swipe).unwrap())));
        }
    }

    #[test]
    fn keys_buttons_and_text_need_no_finger() {
        assert_eq!(steps(&AgentAction::Text { text: "hi".into() }), None);
    }
}
