//! The sort `/proc/profile` puts its samples in order with (`profile.zig`):
//! a heap sort, in place, whose frame is a few words whatever it sorts.
//!
//! `std.mem.sort` is a block sort that keeps buffers of some kilobytes on
//! the stack, and LLVM can inline it into the reader of `/proc/profile`:
//! a frame of 12 KiB on a kernel stack of 16. A heap sort needs no buffer
//! and takes O(n log n) for the hundreds of thousands of samples a run on
//! many CPUs gives. It is not stable: where the order of equal items
//! matters, `before` decides it.
//!
//! No kernel dependencies: tested on the host.

/// Put `items` in order: `before(a, b)` is true when `a` goes before `b`.
pub fn sort(comptime T: type, items: []T, comptime before: fn (T, T) bool) void {
    var n = items.len;
    if (n < 2) return;
    // A heap with the item that goes last at its root, built from the
    // last parent up; then that root swapped to the end, again and again.
    var start = n / 2;
    while (start > 0) {
        start -= 1;
        siftDown(T, items, start, n, before);
    }
    while (n > 1) {
        n -= 1;
        swap(T, items, 0, n);
        siftDown(T, items, 0, n, before);
    }
}

/// Move `items[root]` down the heap of `items[0..n]` until neither child
/// goes after it.
fn siftDown(comptime T: type, items: []T, root: usize, n: usize, comptime before: fn (T, T) bool) void {
    var at = root;
    while (true) {
        var child = 2 * at + 1;
        if (child >= n) return;
        if (child + 1 < n and before(items[child], items[child + 1])) child += 1;
        if (!before(items[at], items[child])) return;
        swap(T, items, at, child);
        at = child;
    }
}

fn swap(comptime T: type, items: []T, a: usize, b: usize) void {
    const t = items[a];
    items[a] = items[b];
    items[b] = t;
}
