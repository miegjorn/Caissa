//! `GET /room-status`: per-room in-flight turn diagnostics, consumed by the
//! SRE watchdog's stuck-turn check (`watch.rs`, `ROOM_STATUS_STUCK_THRESHOLD_SECS`).
//!
//! Restored after commit 071c593 replaced the sidecar/session-map model with
//! one `claude --print` child per turn and dropped the route (Caissa#59). The
//! wire format is unchanged -- `{"rooms":[{room_id, alive, last_activity_secs_ago,
//! processing_secs}]}` -- so the watchdog needs no change. What feeds it changed:
//! there is no per-room child process any more, so `processing_secs` is the age
//! of the oldest turn currently in flight for that room, tracked by [`TurnTracker`].
//!
//! `alive` is always `true`: a room only appears here once a turn has started,
//! and there is no long-lived process whose death could be observed. It is kept
//! because the watchdog's response struct still carries the field.

use super::*;
use std::collections::HashMap;
use std::sync::Mutex;
use std::time::Instant;

#[derive(Default)]
struct Inner {
    next_id: u64,
    /// turn id -> (room label, started at)
    in_flight: HashMap<u64, (String, Instant)>,
    /// room label -> last time a turn started or finished
    last_activity: HashMap<String, Instant>,
}

/// Tracks turns in flight so `/room-status` can report how long each room has
/// been busy. A plain `std::sync::Mutex` held only for map updates (never across
/// an await), so reading status can never block behind a hung turn.
#[derive(Default)]
pub(crate) struct TurnTracker {
    inner: Mutex<Inner>,
}

/// Marks a turn as in flight until dropped. Dropping on every exit path
/// (success, error, panic, task cancellation) is the point: a leaked entry
/// would read as a permanently stuck room.
pub(crate) struct TurnGuard {
    tracker: Arc<TurnTracker>,
    id: u64,
    room: String,
}

impl TurnTracker {
    /// Record that a turn for `room` has started.
    pub(crate) fn begin(self: &Arc<Self>, room: &str) -> TurnGuard {
        self.begin_at(room, Instant::now())
    }

    pub(crate) fn begin_at(self: &Arc<Self>, room: &str, started: Instant) -> TurnGuard {
        let mut inner = self.inner.lock().unwrap_or_else(|p| p.into_inner());
        let id = inner.next_id;
        inner.next_id += 1;
        inner.in_flight.insert(id, (room.to_string(), started));
        inner.last_activity.insert(room.to_string(), Instant::now());
        TurnGuard { tracker: Arc::clone(self), id, room: room.to_string() }
    }

    pub(crate) fn snapshot(&self) -> RoomStatusResponse {
        let inner = self.inner.lock().unwrap_or_else(|p| p.into_inner());
        let mut rooms: Vec<RoomStatusEntry> = inner
            .last_activity
            .iter()
            .map(|(room, last)| {
                let processing_secs = inner
                    .in_flight
                    .values()
                    .filter(|(r, _)| r == room)
                    .map(|(_, started)| started.elapsed().as_secs())
                    .max();
                RoomStatusEntry {
                    room_id: room.clone(),
                    alive: true,
                    last_activity_secs_ago: last.elapsed().as_secs(),
                    processing_secs,
                }
            })
            .collect();
        rooms.sort_by(|a, b| a.room_id.cmp(&b.room_id));
        RoomStatusResponse { rooms }
    }
}

impl Drop for TurnGuard {
    fn drop(&mut self) {
        let mut inner = self.tracker.inner.lock().unwrap_or_else(|p| p.into_inner());
        inner.in_flight.remove(&self.id);
        inner.last_activity.insert(self.room.clone(), Instant::now());
    }
}

#[derive(serde::Serialize)]
pub(crate) struct RoomStatusEntry {
    pub(crate) room_id: String,
    pub(crate) alive: bool,
    pub(crate) last_activity_secs_ago: u64,
    pub(crate) processing_secs: Option<u64>,
}

#[derive(serde::Serialize)]
pub(crate) struct RoomStatusResponse {
    pub(crate) rooms: Vec<RoomStatusEntry>,
}

pub(crate) async fn handle_room_status(State(state): State<Arc<ListenState>>) -> Json<RoomStatusResponse> {
    Json(state.turns.snapshot())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::Duration;

    fn tracker() -> Arc<TurnTracker> {
        Arc::new(TurnTracker::default())
    }

    #[test]
    fn empty_tracker_reports_no_rooms() {
        assert!(tracker().snapshot().rooms.is_empty());
    }

    #[test]
    fn in_flight_turn_reports_processing_secs() {
        let t = tracker();
        let _g = t.begin_at("!a:x", Instant::now() - Duration::from_secs(400));
        let snap = t.snapshot();
        assert_eq!(snap.rooms.len(), 1);
        assert_eq!(snap.rooms[0].room_id, "!a:x");
        assert!(snap.rooms[0].alive);
        // at/above the watchdog's 360s stuck threshold
        assert!(snap.rooms[0].processing_secs.unwrap() >= 400);
    }

    #[test]
    fn finished_turn_clears_processing_but_room_stays_listed() {
        let t = tracker();
        drop(t.begin("!a:x"));
        let snap = t.snapshot();
        assert_eq!(snap.rooms.len(), 1);
        assert_eq!(snap.rooms[0].processing_secs, None);
    }

    #[test]
    fn guard_clears_on_early_return_and_panic_unwind() {
        let t = tracker();
        let t2 = Arc::clone(&t);
        let r = std::panic::catch_unwind(std::panic::AssertUnwindSafe(move || {
            let _g = t2.begin("!p:x");
            panic!("turn blew up");
        }));
        assert!(r.is_err());
        assert_eq!(t.snapshot().rooms[0].processing_secs, None, "leaked in-flight entry would read as a stuck room");
    }

    #[test]
    fn concurrent_turns_in_one_room_report_the_oldest() {
        let t = tracker();
        let _old = t.begin_at("!a:x", Instant::now() - Duration::from_secs(500));
        let _new = t.begin("!a:x");
        let snap = t.snapshot();
        assert_eq!(snap.rooms.len(), 1);
        assert!(snap.rooms[0].processing_secs.unwrap() >= 500);
    }

    #[test]
    fn finishing_one_of_two_concurrent_turns_keeps_the_other_in_flight() {
        let t = tracker();
        let g1 = t.begin_at("!a:x", Instant::now() - Duration::from_secs(500));
        let _g2 = t.begin("!a:x");
        drop(g1);
        let secs = t.snapshot().rooms[0].processing_secs.unwrap();
        assert!(secs < 100, "oldest turn finished; remaining one is fresh, got {secs}");
    }

    #[test]
    fn rooms_are_independent_and_sorted() {
        let t = tracker();
        let _b = t.begin_at("!b:x", Instant::now() - Duration::from_secs(10));
        drop(t.begin("!a:x"));
        let snap = t.snapshot();
        let ids: Vec<_> = snap.rooms.iter().map(|r| r.room_id.as_str()).collect();
        assert_eq!(ids, vec!["!a:x", "!b:x"]);
        assert_eq!(snap.rooms[0].processing_secs, None);
        assert!(snap.rooms[1].processing_secs.is_some());
    }

    fn test_listen_state() -> ListenState {
        ListenState {
            farga_url: String::new(),
            farga_project: "nervi".into(),
            farga_mcp_url: String::new(),
            chronicle_model: String::new(),
            matrix_model: String::new(),
            amassada_url: String::new(),
            dispatcher_mcp_url: String::new(),
            charradissa_mcp_url: String::new(),
            nervi_mcp_url: String::new(),
            fondament_path: String::new(),
            fondament_url: String::new(),
            generation: "nervi-agent".into(),
            sre_matrix_room_id: String::new(),
            backlog_matrix_room_id: String::new(),
            dream_model: String::new(),
            dream_matrix_room_id: String::new(),
            component_name: "nervi".into(),
            nats_url: String::new(),
            turns: Default::default(),
        }
    }

    /// Real HTTP through the real router: proves the route is registered (a 404
    /// here is exactly the regression Caissa#59 found) and the JSON shape.
    #[tokio::test]
    async fn get_room_status_is_routed_and_reports_a_stuck_turn() {
        let state = Arc::new(test_listen_state());
        let _stuck = state.turns.begin_at("!stuck:x", Instant::now() - Duration::from_secs(400));

        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let router = app(Arc::clone(&state));
        tokio::spawn(async move { axum::serve(listener, router).await.unwrap() });

        let resp = reqwest::get(format!("http://{addr}/room-status")).await.unwrap();
        assert_eq!(resp.status(), 200, "/room-status must be routed");
        let body: serde_json::Value = resp.json().await.unwrap();
        let room = &body["rooms"][0];
        assert_eq!(room["room_id"], "!stuck:x");
        assert_eq!(room["alive"], true);
        assert!(room["processing_secs"].as_u64().unwrap() >= 400);
        assert!(room["last_activity_secs_ago"].is_u64());
    }

    #[tokio::test]
    async fn health_still_routed_alongside_room_status() {
        let state = Arc::new(test_listen_state());
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let router = app(state);
        tokio::spawn(async move { axum::serve(listener, router).await.unwrap() });
        assert_eq!(reqwest::get(format!("http://{addr}/health")).await.unwrap().status(), 200);
    }
}
