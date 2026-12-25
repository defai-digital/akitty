//! Ultra throughput: panes that print heavily read their PTYs in turns.
//!
//! A macOS PTY queues 1 KiB of output, so every read hands over at most that much and wakes the
//! program again. With several PTYs busy at once those reads and writes contend in the kernel:
//! on an M3 Max the total for four busy panes was lower than for one. Letting only
//! [`READERS`] readers drain at a time restores it. Standard, the default, never comes here
//! beyond one atomic load per saturated read.
//!
//! When other work competes for the CPU, a reader or the program it reads from waits to be
//! scheduled while its turn stands idle. Turns then start late, and one more reader is let in
//! until they start on time again.
use std::collections::VecDeque;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Condvar, Mutex, MutexGuard, OnceLock};
use std::time::{Duration, Instant};

/// Readers that may drain at once. Two reached the highest total from 4 to 16 busy PTYs. The
/// limit is contention in the kernel, so it does not grow with the number of cores.
const READERS: usize = 2;
/// A turn that starts this long after it was handed over started late. On an idle Mac the
/// hand-over takes about 6 µs.
const LATE: Duration = Duration::from_micros(200);
/// How long one late start keeps the extra reader. A third reader all the time made 32 busy
/// sessions take 13% longer on an idle Mac, where a late start is rare, and 19% less next to 16
/// other busy processes, where they keep coming. 100 ms cost up to 5% on the idle Mac, 25 ms nothing.
const EXTRA_FOR: Duration = Duration::from_millis(25);
/// The longest one reader waits before it reads without a turn. A turn covers one ring slot,
/// normally well under a millisecond, so even 64 busy sessions are served sooner than this. It
/// only bounds a stalled holder, and is long enough that the others do not all give up at once.
const WAIT: Duration = Duration::from_millis(50);
/// A waiting reader looks at its stop flags and the mode at least this often.
const CHECK: Duration = Duration::from_millis(10);

static SHARED: Turns = Turns::new(READERS);

/// The turns every session in this process shares.
pub fn shared() -> &'static Turns {
    &SHARED
}

pub struct Turns {
    ultra: AtomicBool,
    /// [`LATE`], except in tests that must not depend on how busy the machine is.
    late: Duration,
    state: Mutex<State>,
}
struct State {
    readers: usize,
    active: usize,
    /// One more reader may drain until then.
    extra_until: Option<Instant>,
    /// First in, first out: a finished turn passes straight to the longest waiter, so a pane
    /// that never pauses cannot take the next turn from one that is already waiting.
    waiting: VecDeque<Arc<Waiter>>,
}
struct Waiter {
    /// When the turn was handed over. Written only under the state lock.
    granted: OnceLock<Instant>,
    ready: Condvar,
}

/// Held while a reader drains. Dropping it, also on unwind, passes the turn on. A reader that
/// ran out of patience holds one that owns nothing, so it still drains a whole slot.
pub struct Turn<'a>(Option<&'a Turns>);
impl Drop for Turn<'_> {
    fn drop(&mut self) {
        if let Some(turns) = self.0 { turns.pass_on(); }
    }
}

impl State {
    fn has_room(&self) -> bool {
        self.active < self.readers
            || self.active == self.readers && self.extra_until.is_some_and(|until| Instant::now() < until)
    }
    /// Hand free turns to the longest waiters.
    fn hand_over(&mut self) {
        while !self.waiting.is_empty() && self.has_room() {
            let Some(next) = self.waiting.pop_front() else { return };
            self.active += 1;
            let _ = next.granted.set(Instant::now());
            next.ready.notify_one();
        }
    }
}

impl Turns {
    pub const fn new(readers: usize) -> Self {
        Self { ultra: AtomicBool::new(false), late: LATE, state: Mutex::new(State { readers, active: 0, extra_until: None, waiting: VecDeque::new() }) }
    }
    /// Applies to every session sharing these turns, including the ones already running.
    pub fn set_ultra(&self, enabled: bool) {
        self.ultra.store(enabled, Ordering::Relaxed);
    }
    pub fn ultra(&self) -> bool {
        self.ultra.load(Ordering::Relaxed)
    }
    fn lock(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(|poisoned| poisoned.into_inner())
    }
    /// A turn that is free right now, unless another reader is already in line for it.
    pub fn try_take(&self) -> Option<Turn<'_>> {
        let mut state = self.lock();
        if !state.waiting.is_empty() || !state.has_room() { return None; }
        state.active += 1;
        Some(Turn(Some(self)))
    }
    /// Wait in line for a turn. The caller must have published what it read: a program can be
    /// waiting for the reply to those bytes. `stopping` or a switch to Standard ends the wait.
    pub fn wait(&self, stopping: impl Fn() -> bool) -> Turn<'_> {
        self.wait_within(WAIT, stopping)
    }
    fn wait_within(&self, within: Duration, stopping: impl Fn() -> bool) -> Turn<'_> {
        let deadline = Instant::now() + within;
        let mut state = self.lock();
        let waiter = Arc::new(Waiter { granted: OnceLock::new(), ready: Condvar::new() });
        state.waiting.push_back(waiter.clone());
        state.hand_over();
        let granted = loop {
            if let Some(granted) = waiter.granted.get() {
                // A handoff can win the race with cancellation while the reader is asleep.
                if !self.ultra() || stopping() {
                    state.active -= 1;
                    state.hand_over();
                    return Turn(None);
                }
                break granted;
            }
            let now = Instant::now();
            if now >= deadline || !self.ultra() || stopping() {
                // Leaving under the lock means a turn can never be granted to an absent reader.
                state.waiting.retain(|other| !Arc::ptr_eq(other, &waiter));
                return Turn(None);
            }
            state = waiter.ready.wait_timeout(state, CHECK.min(deadline - now)).unwrap_or_else(|poisoned| poisoned.into_inner()).0;
        };
        if granted.elapsed() >= self.late {
            state.extra_until = Some(Instant::now() + EXTRA_FOR);
            state.hand_over();
        }
        Turn(Some(self))
    }
    fn pass_on(&self) {
        let mut state = self.lock();
        state.active -= 1;
        state.hand_over();
    }
    /// Test-only: turns nobody holds, and readers in line.
    #[cfg(test)]
    pub fn counts(&self) -> (usize, usize) {
        let state = self.lock();
        (state.readers.saturating_sub(state.active), state.waiting.len())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::AtomicUsize;
    use std::thread;

    const LONG: Duration = Duration::from_secs(20);

    fn ultra(readers: usize) -> Turns {
        let mut turns = Turns::new(readers);
        turns.late = Duration::MAX;
        turns.set_ultra(true);
        turns
    }
    fn take(turns: &Turns) -> Turn<'_> {
        turns.wait_within(LONG, || false)
    }

    fn wait_until(condition: impl Fn() -> bool) {
        let deadline = Instant::now() + LONG;
        while !condition() {
            assert!(Instant::now() < deadline, "condition was never reached");
            thread::sleep(Duration::from_millis(1));
        }
    }

    #[test]
    fn at_most_the_limit_reads_at_once_and_every_turn_comes_back() {
        let turns = ultra(2);
        let (active, peak) = (AtomicUsize::new(0), AtomicUsize::new(0));
        thread::scope(|scope| {
            for _ in 0..8 {
                scope.spawn(|| for _ in 0..200 {
                    let turn = take(&turns);
                    assert!(turn.0.is_some());
                    peak.fetch_max(active.fetch_add(1, Ordering::SeqCst) + 1, Ordering::SeqCst);
                    thread::yield_now();
                    active.fetch_sub(1, Ordering::SeqCst);
                });
            }
        });
        assert!(peak.load(Ordering::SeqCst) <= 2);
        assert_eq!(turns.counts(), (2, 0));
    }

    #[test]
    fn waiting_readers_are_served_in_order() {
        let turns = ultra(1);
        let order = Mutex::new(Vec::new());
        let held = take(&turns);
        thread::scope(|scope| {
            for index in 0..6 {
                let (turns, order) = (&turns, &order);
                scope.spawn(move || {
                    let _turn = take(turns);
                    order.lock().unwrap().push(index);
                });
                wait_until(|| turns.counts().1 == index + 1);
            }
            drop(held);
        });
        assert_eq!(*order.lock().unwrap(), [0, 1, 2, 3, 4, 5]);
    }

    #[test]
    fn a_stalled_holder_delays_a_reader_only_for_the_limit() {
        let turns = ultra(1);
        let held = take(&turns);
        let late = turns.wait_within(Duration::from_millis(5), || false);
        assert!(late.0.is_none());
        assert_eq!(turns.counts(), (0, 0), "a reader that gave up must not be granted a turn");
        drop(late);
        assert_eq!(turns.counts().0, 0, "a reader without a turn must not return one");
        drop(held);
        assert_eq!(turns.counts().0, 1);
    }

    #[test]
    fn a_panicking_reader_passes_its_turn_on() {
        let turns = ultra(1);
        let failed = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            let _turn = take(&turns);
            panic!("reader failed");
        }));
        assert!(failed.is_err());
        assert!(turns.try_take().is_some());
    }

    #[test]
    fn a_free_turn_is_declined_after_stop_or_switch_to_standard() {
        let turns = ultra(1);
        assert!(turns.wait(|| true).0.is_none());
        turns.set_ultra(false);
        assert!(turns.wait(|| false).0.is_none());
        assert_eq!(turns.counts(), (1, 0));
    }

    #[test]
    fn a_stop_or_a_switch_to_standard_ends_the_wait() {
        let turns = ultra(1);
        let _held = take(&turns);
        assert!(turns.try_take().is_none());
        assert!(turns.wait_within(LONG, || true).0.is_none());
        thread::scope(|scope| {
            let waiting = scope.spawn(|| take(&turns).0.is_some());
            wait_until(|| turns.counts().1 == 1);
            turns.set_ultra(false);
            assert!(!waiting.join().unwrap());
        });
        assert_eq!(turns.counts(), (0, 0));
    }

    #[test]
    fn a_late_start_opens_the_extra_turn() {
        let mut turns = ultra(1);
        turns.late = Duration::ZERO;
        drop(take(&turns));
        assert!(turns.lock().extra_until.is_some(), "every start counts as late here");
        assert_eq!(turns.counts(), (1, 0));
    }

    #[test]
    fn late_starts_admit_one_more_reader_only_for_a_while() {
        let turns = ultra(1);
        let first = turns.try_take().unwrap();
        assert!(turns.try_take().is_none());
        turns.lock().extra_until = Some(Instant::now() + LONG);
        let extra = turns.try_take().expect("one extra reader while turns start late");
        assert!(turns.try_take().is_none(), "never more than one extra");
        turns.lock().extra_until = Some(Instant::now());
        drop(first);
        assert!(turns.try_take().is_none(), "the extra reader counts against the usual limit afterwards");
        drop(extra);
        assert!(turns.try_take().is_some());
        assert_eq!(turns.counts(), (1, 0));
    }
}
