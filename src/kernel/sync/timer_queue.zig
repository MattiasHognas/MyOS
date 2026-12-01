//! A queue of timers ordered by deadline.
//!
//! Only the ordering logic: no clock, no locking, no kernel dependencies.
//! `timer.zig` drives it from the timer interrupt. Tested on the host.
//!
//! A `Timer` is owned by whoever arms it (it usually lives in another
//! structure or on a waiting thread's stack) and must stay valid until it
//! has fired or been cancelled.
//!
//! The queue is a pairing heap through the timers themselves (nothing is
//! allocated): the earliest timer is its root, so asking for the earliest
//! deadline costs nothing (the tickless timer interrupt is set by it);
//! arming is a comparison and a few pointers; cancelling and taking the
//! earliest are logarithmic on average over many operations. It was a
//! sorted list, walked to arm and to cancel: fine for a few sleepers, not
//! for a network connection's timers, armed and cancelled with every
//! segment (several per connection, many connections).

/// One pending timeout.
pub const Timer = struct {
    /// Called when the deadline is reached, with the timer already out of
    /// the queue (so it may be armed again from inside).
    callback: *const fn (*Timer) void,
    /// For the owner's use.
    context: usize = 0,
    /// When it fires. Set by `Queue.add`.
    deadline: u64 = 0,
    /// True while it is in a queue.
    armed: bool = false,
    /// The queue it is in, while armed.
    queue: ?*Queue = null,
    /// Its place among timers with the same deadline: which was armed first.
    seq: u64 = 0,
    /// In the heap: its first child (each later than itself), the next
    /// child of its parent, and the one before it there (its parent, for
    /// a first child). All null when it is not in a queue.
    child: ?*Timer = null,
    next: ?*Timer = null,
    prev: ?*Timer = null,

    /// Whether `a` fires before `b`: the earlier deadline, and of two
    /// with the same one, the one armed first.
    fn before(a: *const Timer, b: *const Timer) bool {
        return a.deadline < b.deadline or (a.deadline == b.deadline and a.seq < b.seq);
    }
};

/// Make one heap of two (each a root, with no siblings): the later one
/// becomes the first child of the earlier, which is returned.
fn meld(x: *Timer, y: *Timer) *Timer {
    const a = if (y.before(x)) y else x;
    const b = if (a == x) y else x;
    b.prev = a;
    b.next = a.child;
    if (a.child) |c| c.prev = b;
    a.child = b;
    return a;
}

/// Make one heap of a list of sibling heaps (the children of a timer that
/// leaves): melded in pairs from the left, then the pairs from the right,
/// which is what keeps the heap shallow. With loops, not recursion: this
/// runs on kernel stacks.
fn meldSiblings(first: ?*Timer) ?*Timer {
    // The pairs, last first, linked through `prev` (a root has no use for it).
    var pairs: ?*Timer = null;
    var rest = first;
    while (rest) |a| {
        const b = a.next;
        rest = if (b) |second| second.next else null;
        a.next = null;
        a.prev = null;
        var pair = a;
        if (b) |second| {
            second.next = null;
            second.prev = null;
            pair = meld(a, second);
        }
        pair.prev = pairs;
        pairs = pair;
    }
    var heap: ?*Timer = null;
    while (pairs) |pair| {
        pairs = pair.prev;
        pair.prev = null;
        heap = if (heap) |h| meld(pair, h) else pair;
    }
    return heap;
}

/// The kernel's timers, ordered by when they are due (a heap).
pub const Queue = struct {
    /// The earliest timer: the heap's root.
    root: ?*Timer = null,
    len: usize = 0,
    /// Counts the timers armed, for `Timer.seq`.
    armed_so_far: u64 = 0,

    /// Put `timer` in the queue to fire at `deadline`. Timers with the same
    /// deadline fire in the order they were added. The timer must not be
    /// armed already.
    pub fn add(self: *Queue, timer: *Timer, deadline: u64) void {
        self.armed_so_far += 1;
        timer.deadline = deadline;
        timer.seq = self.armed_so_far;
        timer.armed = true;
        timer.queue = self;
        timer.child = null;
        timer.next = null;
        timer.prev = null;
        self.root = if (self.root) |r| meld(r, timer) else timer;
        self.len += 1;
    }

    /// Take `timer` out of the queue. Returns true if it was armed, false
    /// if it had already fired or been cancelled (nothing happens then).
    pub fn cancel(self: *Queue, timer: *Timer) bool {
        if (!timer.armed or timer.queue != self) return false; // or armed in some other queue
        if (timer == self.root) {
            self.root = meldSiblings(timer.child);
        } else {
            // Out of its parent's children, then its own children back in.
            const before = timer.prev.?;
            if (before.child == timer) before.child = timer.next else before.next = timer.next;
            if (timer.next) |n| n.prev = before;
            if (meldSiblings(timer.child)) |children| self.root = meld(self.root.?, children);
        }
        self.forget(timer);
        return true;
    }

    /// Remove and return the earliest timer if its deadline is at or
    /// before `now`; null if nothing is due.
    pub fn popExpired(self: *Queue, now: u64) ?*Timer {
        const t = self.root orelse return null;
        if (t.deadline > now) return null;
        self.root = meldSiblings(t.child);
        self.forget(t);
        return t;
    }

    /// `timer` has left the heap: not armed, in no queue, no links.
    fn forget(self: *Queue, timer: *Timer) void {
        timer.child = null;
        timer.next = null;
        timer.prev = null;
        timer.armed = false;
        timer.queue = null;
        self.len -= 1;
    }

    /// The earliest timer in the queue, or null if it is empty.
    pub fn first(self: *const Queue) ?*Timer {
        return self.root;
    }

    /// The earliest deadline in the queue, or null if it is empty.
    pub fn nextDeadline(self: *const Queue) ?u64 {
        return if (self.root) |t| t.deadline else null;
    }

    /// Number of timers waiting.
    pub fn count(self: *const Queue) usize {
        return self.len;
    }

    /// Number of timers waiting with this callback (and, if given, this
    /// context): a test's own timers, among those of the rest of the
    /// kernel. Walks the whole heap, with a loop (kernel stacks).
    pub fn countOf(self: *const Queue, callback: *const fn (*Timer) void, context: ?usize) usize {
        var n: usize = 0;
        var at = self.root;
        while (at) |t| {
            if (t.callback == callback and (context == null or t.context == context.?)) n += 1;
            if (t.child) |c| {
                at = c;
                continue;
            }
            // The next sibling of this timer or of the nearest parent that
            // has one. A first child's `prev` is its parent; another's is
            // the sibling before it.
            var cur = t;
            at = while (true) {
                if (cur.next) |next| break next;
                while (cur.prev) |p| : (cur = p) {
                    if (p.child == cur) break;
                }
                cur = cur.prev orelse break null; // the root: done
            };
        }
        return n;
    }
};
