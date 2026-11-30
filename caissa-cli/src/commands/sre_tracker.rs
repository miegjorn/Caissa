//! Dedup, backoff and recovery for the SRE watchdog (Caissa#185), kept pure and clock-injected so every rule is unit-testable.
//!
//! The watchdog used to publish its WHOLE anomaly list every cycle, so one standing problem became a repair dispatch every five minutes. Now:
//! - an anomaly is identified by a stable key `(component, check)`, never by its message text (which carries a varying error string);
//! - a NEW key is published once (`kind: "alert"`);
//! - a key that is still failing is re-published only as a `kind: "reminder"`, first after 1 h and then at doubling intervals up to 12 h, with
//!   `repeat_count` and `first_seen`, so the consumer can tell a reminder from a new outage;
//! - a key that stops failing is published once as `kind: "recovery"`;
//! - an OPTIONAL component (the dispatcher is parked by hand and may not be deployed at all) is reported only after it has been seen healthy once;
//! - nothing is reported during the watchdog's own startup grace.
//!
//! The wire payload only ADDS fields (`kind`, `details`, `recovered`) to the existing `{"type":"sre-alert","anomalies":[...]}`; the existing
//! `corrier_core::PerceivedMessage::SreAlert` parser ignores unknown fields, so an old consumer keeps working (tested below).

use std::collections::{HashMap, HashSet};
use std::time::{Duration, Instant};

use chrono::{DateTime, Utc};
use serde_json::{json, Value};

pub const FIRST_REMINDER: Duration = Duration::from_secs(3600);
pub const MAX_REMINDER: Duration = Duration::from_secs(12 * 3600);
pub const DEFAULT_STARTUP_GRACE_SECS: u64 = 120;
/// Components probed on `/health` that may legitimately be absent. Extended with `WATCHDOG_OPTIONAL` (comma separated).
pub const DEFAULT_OPTIONAL: &[&str] = &["dispatcher"];

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Observation {
    /// Stable identity, e.g. `dispatcher/health`.
    pub key: String,
    pub message: String,
}

/// One anomaly as it goes on the wire.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Reported {
    pub key: String,
    pub message: String,
    pub first_seen: DateTime<Utc>,
    /// 0 for a new alert, 1 for the first reminder, and so on.
    pub repeat_count: u32,
}

#[derive(Debug, Default, PartialEq, Eq)]
pub struct Update {
    pub new: Vec<Reported>,
    pub reminders: Vec<Reported>,
    pub recovered: Vec<Reported>,
}

struct State {
    message: String,
    first_seen: DateTime<Utc>,
    repeat_count: u32,
    interval: Duration,
    next_due: Instant,
}

pub struct AlertTracker {
    active: HashMap<String, State>,
    first_reminder: Duration,
    max_reminder: Duration,
}

impl Default for AlertTracker {
    fn default() -> Self {
        Self::with_intervals(FIRST_REMINDER, MAX_REMINDER)
    }
}

impl AlertTracker {
    pub fn with_intervals(first_reminder: Duration, max_reminder: Duration) -> Self {
        Self { active: HashMap::new(), first_reminder, max_reminder }
    }

    /// Fold one cycle's observations into the state and say what has to be published. Output order is deterministic (sorted by key).
    pub fn update(&mut self, now: Instant, wall: DateTime<Utc>, observations: &[Observation]) -> Update {
        let mut seen: HashMap<&str, &str> = HashMap::new();
        for o in observations {
            seen.insert(o.key.as_str(), o.message.as_str()); // a repeated key in one cycle: the last message wins
        }
        let mut out = Update::default();
        for (key, message) in &seen {
            match self.active.get_mut(*key) {
                None => {
                    self.active.insert(
                        (*key).to_string(),
                        State {
                            message: (*message).to_string(),
                            first_seen: wall,
                            repeat_count: 0,
                            interval: self.first_reminder,
                            next_due: now + self.first_reminder,
                        },
                    );
                    out.new.push(Reported { key: (*key).to_string(), message: (*message).to_string(), first_seen: wall, repeat_count: 0 });
                }
                Some(st) => {
                    st.message = (*message).to_string();
                    if now >= st.next_due {
                        st.repeat_count += 1;
                        out.reminders.push(Reported { key: (*key).to_string(), message: st.message.clone(), first_seen: st.first_seen, repeat_count: st.repeat_count });
                        st.interval = (st.interval * 2).min(self.max_reminder);
                        st.next_due = now + st.interval;
                    }
                }
            }
        }
        let gone: Vec<String> = self.active.keys().filter(|k| !seen.contains_key(k.as_str())).cloned().collect();
        for key in gone {
            if let Some(st) = self.active.remove(&key) {
                out.recovered.push(Reported { key, message: st.message, first_seen: st.first_seen, repeat_count: st.repeat_count });
            }
        }
        out.new.sort_by(|a, b| a.key.cmp(&b.key));
        out.reminders.sort_by(|a, b| a.key.cmp(&b.key));
        out.recovered.sort_by(|a, b| a.key.cmp(&b.key));
        out
    }

    /// Delivery of a NEW alert failed everywhere: forget the keys so the next cycle reports them as new again instead of silently losing them.
    pub fn forget(&mut self, keys: &[String]) {
        for k in keys {
            self.active.remove(k);
        }
    }

    /// Delivery of a reminder failed everywhere: make it due again on the next cycle.
    pub fn reminder_due_again(&mut self, now: Instant, keys: &[String]) {
        for k in keys {
            if let Some(st) = self.active.get_mut(k) {
                st.next_due = now;
                st.repeat_count = st.repeat_count.saturating_sub(1);
            }
        }
    }

    pub fn active_len(&self) -> usize {
        self.active.len()
    }
}

/// Which components may be absent: the defaults plus `WATCHDOG_OPTIONAL`.
pub fn parse_optional(env: Option<&str>) -> HashSet<String> {
    let mut set: HashSet<String> = DEFAULT_OPTIONAL.iter().map(|s| (*s).to_string()).collect();
    if let Some(list) = env {
        for n in list.split(',').map(str::trim).filter(|s| !s.is_empty()) {
            set.insert(n.to_string());
        }
    }
    set
}

/// "Seen healthy once" memory for optional components.
#[derive(Default)]
pub struct OptionalGate {
    seen_healthy: HashSet<String>,
    noted: HashSet<String>,
}

impl OptionalGate {
    pub fn observe_ok(&mut self, name: &str) {
        self.seen_healthy.insert(name.to_string());
    }
    /// May a failing OPTIONAL component be reported? Only once it has been seen healthy.
    pub fn may_report(&self, name: &str) -> bool {
        self.seen_healthy.contains(name)
    }
    /// True the first time it is asked about `name`, so "never seen healthy" is logged once, not every cycle.
    pub fn first_note(&mut self, name: &str) -> bool {
        self.noted.insert(name.to_string())
    }
}

/// Is the watchdog still inside its own startup grace (it restarts with its pod, so everything it probes looks briefly down)?
pub fn in_startup_grace(started: Instant, now: Instant, grace: Duration) -> bool {
    now.saturating_duration_since(started) < grace
}

pub fn startup_grace_from_env(env: Option<&str>) -> Duration {
    Duration::from_secs(env.and_then(|v| v.trim().parse().ok()).unwrap_or(DEFAULT_STARTUP_GRACE_SECS))
}

fn detail(r: &Reported) -> Value {
    json!({ "key": r.key, "message": r.message, "first_seen": r.first_seen.to_rfc3339(), "repeat_count": r.repeat_count })
}

/// The `occitan.sre.alerts` payload. `kind` is `alert`, `reminder` or `recovery`. `anomalies` (plain strings) keeps the shape the existing
/// consumer reads; for a recovery it is EMPTY and the recovered keys are in `recovered`.
pub fn alert_payload(kind: &str, project: &str, now: DateTime<Utc>, items: &[Reported]) -> Value {
    let recovery = kind == "recovery";
    let anomalies: Vec<&str> = if recovery { vec![] } else { items.iter().map(|r| r.message.as_str()).collect() };
    let mut v = json!({
        "type": "sre-alert",
        "project": project,
        "source": "sre-watchdog",
        "kind": kind,
        "anomaly_count": anomalies.len(),
        "anomalies": anomalies,
        "timestamp": now.to_rfc3339(),
    });
    let details: Vec<Value> = items.iter().map(detail).collect();
    v[if recovery { "recovered" } else { "details" }] = Value::Array(details);
    v
}

/// What the consumer should do with a message, read from its raw JSON (the existing `PerceivedMessage` has no `kind`).
#[derive(Debug, PartialEq, Eq)]
pub enum AlertAction {
    /// Dispatch repair tasks (a new outage).
    Dispatch,
    /// Already reported and dispatched: do not dispatch again. `max_repeat` is the highest repeat_count among the anomalies.
    Reminder { max_repeat: u32 },
    /// Nothing to dispatch (a recovery, or an empty list).
    Ignore,
}

pub fn classify_alert(raw: &str) -> AlertAction {
    let v: Value = match serde_json::from_str(raw) {
        Ok(v) => v,
        Err(_) => return AlertAction::Dispatch, // not ours to judge: the typed parser reports a bad message
    };
    let empty = v.get("anomalies").and_then(Value::as_array).map(|a| a.is_empty()).unwrap_or(false);
    match v.get("kind").and_then(Value::as_str) {
        Some("recovery") => AlertAction::Ignore,
        _ if empty => AlertAction::Ignore,
        Some("reminder") => {
            let max_repeat = v
                .get("details")
                .and_then(Value::as_array)
                .map(|d| d.iter().filter_map(|x| x.get("repeat_count").and_then(Value::as_u64)).max().unwrap_or(1) as u32)
                .unwrap_or(1);
            AlertAction::Reminder { max_repeat }
        }
        _ => AlertAction::Dispatch, // "alert", or an old producer with no kind
    }
}

/// After this many reminders (about 7 hours with the 1 h doubling schedule) Guilhem escalates instead of staying quiet.
pub const ESCALATE_AFTER_REMINDERS: u32 = 3;

#[cfg(test)]
mod tests {
    use super::*;

    fn obs(key: &str, msg: &str) -> Observation {
        Observation { key: key.into(), message: msg.into() }
    }
    fn wall(n: i64) -> DateTime<Utc> {
        DateTime::from_timestamp(1_700_000_000 + n, 0).unwrap()
    }

    #[test]
    fn a_new_anomaly_is_reported_once_and_then_stays_quiet() {
        let mut t = AlertTracker::default();
        let t0 = Instant::now();
        let u = t.update(t0, wall(0), &[obs("dispatcher/health", "dispatcher /health unreachable: e1")]);
        assert_eq!(u.new.len(), 1);
        assert_eq!(u.new[0].key, "dispatcher/health");
        assert_eq!(u.new[0].repeat_count, 0);
        // the next 11 cycles (5 minutes apart, 55 minutes) report nothing at all
        for i in 1..12 {
            let u = t.update(t0 + Duration::from_secs(300 * i), wall(300 * i as i64), &[obs("dispatcher/health", "dispatcher /health unreachable: e1")]);
            assert_eq!(u, Update::default(), "cycle {i} must be silent");
        }
    }

    #[test]
    fn the_key_is_the_component_and_check_not_the_message_text() {
        let mut t = AlertTracker::default();
        let t0 = Instant::now();
        t.update(t0, wall(0), &[obs("dispatcher/health", "unreachable: connection refused")]);
        // a different error string for the same key is still the same anomaly
        let u = t.update(t0 + Duration::from_secs(300), wall(300), &[obs("dispatcher/health", "unreachable: dns error")]);
        assert_eq!(u, Update::default());
    }

    #[test]
    fn a_second_component_failing_is_a_new_alert_without_repeating_the_first() {
        let mut t = AlertTracker::default();
        let t0 = Instant::now();
        t.update(t0, wall(0), &[obs("dispatcher/health", "d down")]);
        let u = t.update(t0 + Duration::from_secs(300), wall(300), &[obs("dispatcher/health", "d down"), obs("farga/health", "f down")]);
        assert_eq!(u.new.len(), 1);
        assert_eq!(u.new[0].key, "farga/health");
        assert!(u.reminders.is_empty() && u.recovered.is_empty());
    }

    #[test]
    fn reminders_come_after_1h_then_double_up_to_a_12h_cap() {
        let mut t = AlertTracker::default();
        let t0 = Instant::now();
        t.update(t0, wall(0), &[obs("k", "m")]);
        let mut at = Duration::ZERO;
        let mut gaps = vec![];
        let mut last = Duration::ZERO;
        let mut n = 0;
        // sample every 5 minutes for 80 hours
        for step in 1..=(80 * 12) {
            at = Duration::from_secs(300 * step);
            let u = t.update(t0 + at, wall(at.as_secs() as i64), &[obs("k", "m")]);
            if let Some(r) = u.reminders.first() {
                n += 1;
                assert_eq!(r.repeat_count, n, "repeat_count counts reminders");
                gaps.push((at - last).as_secs() / 3600);
                last = at;
            }
        }
        let _ = at;
        // 1h, then +2h, +4h, +8h, then capped at +12h
        assert_eq!(&gaps[..5], &[1, 2, 4, 8, 12]);
        assert!(gaps[5..].iter().all(|g| *g == 12), "the cap holds: {gaps:?}");
    }

    #[test]
    fn a_reminder_keeps_first_seen_from_the_original_alert() {
        let mut t = AlertTracker::default();
        let t0 = Instant::now();
        t.update(t0, wall(100), &[obs("k", "m")]);
        let u = t.update(t0 + FIRST_REMINDER, wall(100 + 3600), &[obs("k", "m")]);
        assert_eq!(u.reminders[0].first_seen, wall(100));
    }

    #[test]
    fn a_cleared_key_is_a_recovery_once_and_a_return_is_a_new_alert() {
        let mut t = AlertTracker::default();
        let t0 = Instant::now();
        t.update(t0, wall(0), &[obs("dispatcher/health", "down")]);
        let u = t.update(t0 + Duration::from_secs(300), wall(300), &[]);
        assert_eq!(u.recovered.len(), 1);
        assert_eq!(u.recovered[0].key, "dispatcher/health");
        assert_eq!(u.recovered[0].first_seen, wall(0));
        assert_eq!(t.active_len(), 0);
        // no second recovery
        assert_eq!(t.update(t0 + Duration::from_secs(600), wall(600), &[]), Update::default());
        // failing again later is a NEW outage (repeat_count 0, new first_seen)
        let u = t.update(t0 + Duration::from_secs(900), wall(900), &[obs("dispatcher/health", "down again")]);
        assert_eq!(u.new.len(), 1);
        assert_eq!(u.new[0].first_seen, wall(900));
    }

    #[test]
    fn a_failed_delivery_is_retried_not_lost() {
        let mut t = AlertTracker::default();
        let t0 = Instant::now();
        let u = t.update(t0, wall(0), &[obs("k", "m")]);
        t.forget(&[u.new[0].key.clone()]);
        let u = t.update(t0 + Duration::from_secs(300), wall(300), &[obs("k", "m")]);
        assert_eq!(u.new.len(), 1, "forgotten after a failed delivery, so it is new again");
        // a failed reminder is due again on the next cycle
        let mut t = AlertTracker::default();
        t.update(t0, wall(0), &[obs("k", "m")]);
        let u = t.update(t0 + FIRST_REMINDER, wall(3600), &[obs("k", "m")]);
        assert_eq!(u.reminders.len(), 1);
        t.reminder_due_again(t0 + FIRST_REMINDER, &["k".to_string()]);
        let u = t.update(t0 + FIRST_REMINDER + Duration::from_secs(300), wall(3900), &[obs("k", "m")]);
        assert_eq!(u.reminders.len(), 1);
        assert_eq!(u.reminders[0].repeat_count, 1, "the failed reminder's count is not consumed");
    }

    #[test]
    fn a_repeated_key_in_one_cycle_counts_once() {
        let mut t = AlertTracker::default();
        let u = t.update(Instant::now(), wall(0), &[obs("k", "first"), obs("k", "second")]);
        assert_eq!(u.new.len(), 1);
        assert_eq!(u.new[0].message, "second");
    }

    #[test]
    fn optional_components_default_to_the_dispatcher_and_extend_from_the_env() {
        let d = parse_optional(None);
        assert!(d.contains("dispatcher") && d.len() == 1);
        let e = parse_optional(Some(" corrier , ,nervi-mcp"));
        assert!(e.contains("dispatcher") && e.contains("corrier") && e.contains("nervi-mcp") && e.len() == 3);
    }

    #[test]
    fn an_optional_component_never_seen_healthy_is_not_reported_but_once_healthy_then_down_is() {
        let mut gate = OptionalGate::default();
        assert!(!gate.may_report("dispatcher"), "never seen healthy: not deployed as far as we know");
        assert!(gate.first_note("dispatcher"), "noted once");
        assert!(!gate.first_note("dispatcher"), "and only once");
        gate.observe_ok("dispatcher");
        assert!(gate.may_report("dispatcher"), "healthy once, so a later failure is a real outage");
        assert!(!gate.may_report("corrier"), "the memory is per component");
    }

    #[test]
    fn the_startup_grace_suppresses_until_it_has_elapsed() {
        let started = Instant::now();
        assert!(in_startup_grace(started, started, Duration::from_secs(120)));
        assert!(in_startup_grace(started, started + Duration::from_secs(119), Duration::from_secs(120)));
        assert!(!in_startup_grace(started, started + Duration::from_secs(120), Duration::from_secs(120)));
        assert!(!in_startup_grace(started, started + Duration::from_secs(10), Duration::ZERO), "a zero grace disables it");
        assert_eq!(startup_grace_from_env(None), Duration::from_secs(120));
        assert_eq!(startup_grace_from_env(Some("30")), Duration::from_secs(30));
        assert_eq!(startup_grace_from_env(Some("nonsense")), Duration::from_secs(120));
    }

    #[test]
    fn the_alert_payload_adds_fields_and_the_existing_consumer_still_parses_it() {
        let item = Reported { key: "dispatcher/health".into(), message: "dispatcher /health unreachable: x".into(), first_seen: wall(0), repeat_count: 0 };
        for kind in ["alert", "reminder"] {
            let p = alert_payload(kind, "occitan", wall(10), std::slice::from_ref(&item)).to_string();
            // the exact typed parser the consumer uses today (it has no `kind`, `details` or `recovered`)
            match serde_json::from_str::<corrier_core::PerceivedMessage>(&p).unwrap() {
                corrier_core::PerceivedMessage::SreAlert { anomalies } => assert_eq!(anomalies, vec!["dispatcher /health unreachable: x".to_string()]),
                other => panic!("parsed as {other:?}"),
            }
            let v: Value = serde_json::from_str(&p).unwrap();
            assert_eq!(v["kind"], kind);
            assert_eq!(v["details"][0]["key"], "dispatcher/health");
            assert_eq!(v["details"][0]["repeat_count"], 0);
            assert_eq!(v["details"][0]["first_seen"], wall(0).to_rfc3339());
            assert_eq!(v["anomaly_count"], 1);
        }
    }

    #[test]
    fn the_recovery_payload_has_no_anomalies_so_an_old_consumer_dispatches_nothing() {
        let item = Reported { key: "dispatcher/health".into(), message: "m".into(), first_seen: wall(0), repeat_count: 2 };
        let p = alert_payload("recovery", "occitan", wall(10), &[item]);
        assert_eq!(p["kind"], "recovery");
        assert_eq!(p["anomalies"], json!([]));
        assert_eq!(p["anomaly_count"], 0);
        assert_eq!(p["recovered"][0]["key"], "dispatcher/health");
        assert_eq!(p["recovered"][0]["repeat_count"], 2);
        assert!(p.get("details").is_none());
        assert_eq!(classify_alert(&p.to_string()), AlertAction::Ignore);
    }

    #[test]
    fn the_consumer_dispatches_a_new_alert_stays_quiet_on_a_reminder_and_ignores_a_recovery() {
        let item = |n| Reported { key: "k".into(), message: "m".into(), first_seen: wall(0), repeat_count: n };
        assert_eq!(classify_alert(&alert_payload("alert", "p", wall(0), &[item(0)]).to_string()), AlertAction::Dispatch);
        assert_eq!(classify_alert(&alert_payload("reminder", "p", wall(0), &[item(2), item(5)]).to_string()), AlertAction::Reminder { max_repeat: 5 });
        // an OLD producer (no kind) is a new alert: dispatching is the old behaviour
        assert_eq!(classify_alert(r#"{"type":"sre-alert","anomalies":["x"]}"#), AlertAction::Dispatch);
        // an empty list never dispatches, whatever its kind
        assert_eq!(classify_alert(r#"{"type":"sre-alert","kind":"alert","anomalies":[]}"#), AlertAction::Ignore);
        // garbage is left to the typed parser
        assert_eq!(classify_alert("not json"), AlertAction::Dispatch);
    }
}
