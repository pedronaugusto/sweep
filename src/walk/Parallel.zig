//! A walk whose directories are read by several tasks of the caller's
//! `std.Io`. It returns the entries a `Walk` with the same options returns.
//!
//! A directory comes before anything below it, or after all of it with
//! `Options.contents_first`. The names of one directory come in the order asked
//! among themselves, but that with `contents_first` a directory among them
//! comes when what is below it is done. Nothing else is ordered, `Order.lexical`
//! apart, which reads everything first and orders all of it.
const Parallel = @This();
const std = @import("std");
const aegis = @import("aegis");
const glob = @import("../glob.zig");
const ignore = @import("../ignore.zig");
const options_mod = @import("options.zig");
const Collected = @import("Collected.zig");
const Descent = @import("Descent.zig");
const Judge = @import("Judge.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Entry = options_mod.Entry;
const NextError = options_mod.NextError;

/// Private: decides for the tasks to start from, and for a walk that has none.
judge: Judge,
/// Private: what is walked by the caller's own task, where no other could be started.
descent: Descent = .{},
/// Private: what the tasks share, or null where there are none.
shared: ?*Shared = null,
/// Private: the entries being returned.
batch: ?*Batch = null,
/// Private: the next of `batch`.
index: usize = 0,
/// Private: every match, in lexical order.
collected: ?Collected = null,

/// How a walk on several tasks is made, and what it may hold.
pub const Options = struct {
    /// What is walked, and how. The guide and an `Order.siblings` function are
    /// called from several tasks at once, and the ignore stack is asked, and its
    /// list of what was skipped read, by nobody else until `deinit`.
    walk: options_mod.Options = .{},
    /// The most tasks started.
    tasks: u16 = 8,
    /// The most directories kept open for others below them to be opened from,
    /// beside the first. Each task has up to three more open while it reads one.
    max_open: usize = 64,
    /// The most bytes of entries waiting for `next`: past it a task waits
    /// before it reads on. It is asked after each batch, about 32 KiB a task.
    waiting_entries: aegis.units.Bytes(usize) = .fromRaw(4 << 20),
    /// The most bytes of directories waiting to be read. Past it a task walks
    /// what it finds itself, depth first, with one directory open a level as a
    /// `Walk` has.
    waiting_directories: aegis.units.Bytes(usize) = .fromRaw(64 << 20),
};

/// A task hands over what it found once its entries take this much.
const batch_bytes = 32 << 10;
/// Or once it found this many directories, for idle tasks to take.
const batch_directories = 64;

/// Entries and failures in the order they are returned.
const Batch = struct {
    after: ?*Batch = null,
    /// The paths, one after another.
    text: std.ArrayList(u8) = .empty,
    items: std.ArrayList(Item) = .empty,

    const Item = union(enum) {
        entry: struct { start: usize, len: usize, entry: Entry },
        failure: NextError,
    };

    fn destroy(b: *Batch, gpa: Allocator) void {
        b.text.deinit(gpa);
        b.items.deinit(gpa);
        gpa.destroy(b);
    }

    fn clear(b: *Batch) void {
        b.after = null;
        b.text.clearRetainingCapacity();
        b.items.clearRetainingCapacity();
    }

    fn size(b: *const Batch) usize {
        return b.text.items.len + (b.items.items.len * @sizeOf(Item));
    }

    fn add(b: *Batch, gpa: Allocator, entry: Entry, path: []const u8) Allocator.Error!void {
        try b.items.ensureUnusedCapacity(gpa, 1);
        const at = b.text.items.len;
        try b.text.appendSlice(gpa, path);
        b.items.appendAssumeCapacity(.{ .entry = .{ .start = at, .len = path.len, .entry = entry } });
    }
};

/// A directory to be read, and once it is, what is still needed of it below.
const Node = struct {
    /// The directory it was found in, or null for the one the walk starts at.
    above: ?*Node,
    /// Its path. Owned.
    path: []u8,
    /// The next one waiting, or in a task's list.
    next: ?*Node = null,
    /// The entry returned once everything below was, and the directory closed.
    after: ?Entry = null,
    /// Set as it is opened, by the one task that reads it; read by those that
    /// take what it found.
    place: ?Judge.Place = null,
    dir: ?aegis.own.Dir = null,
    /// The levels of its own ignore files, where it has any.
    rules: ?ignore.Stack = null,

    // What follows is read and written under the lock.

    /// Whether `dir` stays open for what is below. Decided before anything below is
    /// seen by another task, and the same from then on.
    kept: bool = false,
    decided: bool = false,
    /// Itself and the directories found in it that are not finished.
    unfinished: usize = 1,
    /// Whoever still looks at it: itself until it is read, each node below it, each task whose
    /// ignore stack stands at it.
    refs: usize = 1,

    fn create(gpa: Allocator, above: ?*Node, path: []const u8) Allocator.Error!*Node {
        const node = try gpa.create(Node);
        errdefer gpa.destroy(node);
        node.* = .{ .above = above, .path = try gpa.dupe(u8, path) };
        return node;
    }

    fn destroy(node: *Node, gpa: Allocator, io: Io) void {
        node.close(io);
        if (node.rules) |*stack| stack.deinit();
        if (node.place) |*place| place.deinit(gpa);
        gpa.free(node.path);
        gpa.destroy(node);
    }

    fn close(node: *Node, io: Io) void {
        if (node.dir) |*dir| dir.deinit(io);
        node.dir = null;
    }

    fn name(node: *const Node) []const u8 {
        return node.path[if (std.mem.findScalarLast(u8, node.path, '/')) |slash| slash + 1 else 0..];
    }

    /// The bytes it takes while it waits.
    fn size(node: *const Node) usize {
        return @sizeOf(Node) + node.path.len;
    }

    /// Lets go of a node, and of those above it nobody else looks at.
    fn release(node: *Node, gpa: Allocator, io: Io) void {
        var at: ?*Node = node;
        while (at) |held| {
            held.refs -= 1;
            if (held.refs > 0) return;
            at = held.above;
            held.destroy(gpa, io);
        }
    }
};

const State = struct {
    /// Directories to be read, the last found first: so few wait at a time.
    waiting: ?*Node = null,
    /// What they take.
    waiting_bytes: usize = 0,
    /// Batches to be returned, the oldest first.
    first: ?*Batch = null,
    last: ?*Batch = null,
    /// What they take.
    batch_bytes: usize = 0,
    /// Batches to be filled again.
    spare: ?*Batch = null,
    /// Directories kept open.
    kept: usize = 0,
    /// A task ran out of memory since `next` last said so.
    out_of_memory: bool = false,
    /// A task was canceled, and what it was reading is lost.
    canceled: bool = false,
    /// Every directory was read.
    done: bool = false,
    /// `next` waits for a batch, however small.
    asking: bool = false,

    fn queue(s: *State, batch: *Batch) void {
        s.batch_bytes += batch.size();
        if (s.last) |last| last.after = batch else s.first = batch;
        s.last = batch;
    }
};

const Shared = struct {
    gpa: Allocator,
    options: Options,
    group: Io.Group = .init,
    state: aegis.sync.BlockingGuarded(State),
    /// A directory waits, or there will be none.
    work: aegis.sync.Condition = .init(),
    /// A batch waits, or something else `next` returns.
    ready: aegis.sync.Condition = .init(),
    /// Batches were taken.
    room: aegis.sync.Condition = .init(),
    tasks: []Task,
    /// How many of `tasks` were made.
    made: usize = 0,
    /// The caller's ignore stack: the levels every task borrows, and the list
    /// of what was skipped, which is under the lock.
    rules: ?*ignore.Stack,
    /// Where that stack stood before the walk.
    mark: ?ignore.Mark,

    const Guard = aegis.sync.BlockingGuarded(State).Guard;
};

/// Whether `bytes`, if any, are as many as `limit`.
fn reaches(bytes: usize, limit: aegis.units.Bytes(usize)) bool {
    return bytes > 0 and aegis.units.Bytes(usize).fromRaw(bytes).compare(limit) != .lt;
}

fn wait(guard: *Shared.Guard, condition: *aegis.sync.Condition, io: Io) Io.Cancelable!void {
    guard.wait(condition, io, .none) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        // unreachable: no timeout was given, and a condition has room for more waiters than `Options.tasks` can count
        error.Timeout, error.WaiterLimit => unreachable,
    };
}

/// Starts a walk, as `Walk.open` does. `gpa`, and the allocator of an ignore
/// stack, are used from several tasks at once. Where `io` can start no
/// task the walk is the caller's own, with nothing kept waiting.
pub fn open(gpa: Allocator, io: Io, dir: Io.Dir, matcher: options_mod.Matcher, options: Options) options_mod.OpenError!Parallel {
    if (Judge.separatorOf(matcher) != '/') return error.InvalidSeparator;
    var p: Parallel = .{ .judge = try .init(gpa, matcher, options.walk) };
    errdefer p.deinit(io);
    if (options.walk.order == .lexical) p.collected = .{ .paths = .{ .gpa = gpa } };
    var entered = (try p.judge.start(io, dir)) orelse return p;
    p.start(io, &entered, options) catch |err| {
        p.judge.leave(io, &entered);
        return err;
    };
    if (p.shared == null) try p.descent.push(io, &p.judge, &entered);
    return p;
}

/// Ends the walk, wherever it stands: cancels every task and waits for it, then
/// releases every directory and buffer. The caller's directory stays open.
pub fn deinit(p: *Parallel, io: Io) void {
    if (p.shared) |shared| {
        if (p.batch) |batch| batch.destroy(p.judge.gpa);
        end(shared, io);
    }
    p.descent.deinit(io, &p.judge);
    if (p.collected) |*all| all.deinit();
    p.judge.deinit();
    p.* = undefined;
}

/// The next match, as it is found. Null once there is none.
///
/// A failure no guide passes over is returned as it comes, among the entries;
/// the next call goes on. `error.OutOfMemory` may be a task's: the directory it was
/// reading is then not walked further. The path is borrowed until
/// the next call or deinit.
pub fn next(p: *Parallel, io: Io) NextError!?Entry {
    if (p.collected) |*all| return all.next(io, p, p.judge.options.contents_first);
    return p.nextRaw(io);
}

/// Private: the next match as the tasks find them.
pub fn nextRaw(p: *Parallel, io: Io) NextError!?Entry {
    const shared = p.shared orelse return p.descent.next(io, &p.judge);
    while (true) {
        if (p.batch) |batch| if (p.index < batch.items.items.len) {
            const item = batch.items.items[p.index];
            p.index += 1;
            switch (item) {
                .failure => |err| return err,
                .entry => |held| {
                    var entry = held.entry;
                    entry.path = batch.text.items[held.start..][0..held.len];
                    return entry;
                },
            }
        };
        if (!try p.takeBatch(io, shared)) return null;
    }
}

/// Takes the oldest batch, once there is one. False at the end of the walk.
fn takeBatch(p: *Parallel, io: Io, shared: *Shared) (Allocator.Error || Io.Cancelable)!bool {
    var guard = try shared.state.acquire(io);
    defer guard.deinit(io);
    if (p.batch) |batch| {
        batch.clear();
        const state = guard.value();
        batch.after = state.spare;
        state.spare = batch;
        p.batch = null;
    }
    while (true) {
        const state = guard.value();
        if (state.first) |batch| {
            state.first = batch.after;
            if (batch.after == null) state.last = null;
            state.batch_bytes -= batch.size();
            batch.after = null;
            p.batch = batch;
            p.index = 0;
            shared.room.broadcast(io);
            return true;
        }
        if (state.out_of_memory) {
            state.out_of_memory = false;
            return error.OutOfMemory;
        }
        if (state.canceled) return error.Canceled;
        if (state.done) return false;
        state.asking = true;
        defer guard.value().asking = false;
        try wait(&guard, &shared.ready, io);
    }
}

/// Starts the tasks on `entered`, which they own then. Where none could be
/// started `shared` stays null and `entered` the caller's.
fn start(p: *Parallel, io: Io, entered: *Judge.Entered, options: Options) options_mod.OpenError!void {
    if (options.tasks == 0) return;
    const gpa = p.judge.gpa;
    const shared = try gpa.create(Shared);
    const root = Node.create(gpa, null, p.judge.path.items) catch |err| {
        gpa.destroy(shared);
        return err;
    };
    const tasks = gpa.alloc(Task, options.tasks) catch |err| {
        root.destroy(gpa, io);
        gpa.destroy(shared);
        return err;
    };
    // The first is kept open whatever the bound, and closed as any is.
    root.kept = true;
    root.decided = true;
    shared.* = .{
        .gpa = gpa,
        .options = options,
        .state = .init(.{ .waiting = root, .waiting_bytes = root.size(), .kept = 1 }),
        .tasks = tasks,
        .rules = p.judge.rules,
        .mark = null,
    };
    // Every task is made before one runs: from then on the stack and the
    // set they are made from are shared.
    errdefer {
        end(shared, io);
        p.shared = null;
    }
    for (tasks) |*task| {
        try task.init(shared, &p.judge);
        shared.made += 1;
    }
    root.place = entered.place;
    root.dir = entered.dir.move();
    p.shared = shared;
    var started: usize = 0;
    for (tasks) |*task| {
        // As many as the caller's Io has is enough.
        shared.group.concurrent(io, Task.run, .{ task, io }) catch |err| switch (err) {
            error.ConcurrencyUnavailable => break,
        };
        started += 1;
    }
    if (started > 0) {
        shared.mark = entered.mark;
        return;
    }
    entered.dir = root.dir.?.move();
    root.dir = null;
    root.place = null;
    end(shared, io);
    p.shared = null;
}

/// Cancels the tasks, waits for them, and frees what they left.
fn end(shared: *Shared, io: Io) void {
    const gpa = shared.gpa;
    shared.group.cancel(io);
    for (shared.tasks[0..shared.made]) |*task| task.deinit(io);
    gpa.free(shared.tasks);
    // No task is left to lock it from.
    const state = shared.state.teardown();
    while (state.waiting) |node| {
        state.waiting = node.next;
        node.release(gpa, io);
    }
    for ([_]?*Batch{ state.first, state.spare }) |list| {
        var at = list;
        while (at) |batch| {
            at = batch.after;
            batch.destroy(gpa);
        }
    }
    if (shared.mark) |mark| shared.rules.?.popTo(mark);
    gpa.destroy(shared);
}

/// One of the tasks that read directories: what it needs for itself.
const Task = struct {
    shared: *Shared,
    judge: Judge,
    /// What it walks depth first, once enough directories wait.
    descent: Descent = .{},
    /// Its own over the matcher's set.
    cache: ?glob.Set.Cache,
    /// Its own over the levels of the caller's stack and of the nodes it stands at.
    rules: ?ignore.Stack,
    /// The nodes whose levels are on `rules`, outermost first, and where it
    /// stood below each.
    standing: std.ArrayList(struct { node: *Node, mark: ignore.Mark }) = .empty,
    /// The innermost node whose levels it stands at, held so that it stays.
    held: ?*Node = null,
    /// The nodes from one up to another.
    line: std.ArrayList(*Node) = .empty,
    /// The node it reads, or null between two.
    node: ?*Node = null,
    /// What it found and has not handed over.
    batch: ?*Batch = null,
    /// The directories, the first found first.
    children: ?*Node = null,
    last_child: ?*Node = null,
    children_count: usize = 0,
    children_bytes: usize = 0,
    /// Whether, when last looked, as many directories waited as may.
    crowded: bool = false,

    /// Makes a task that decides as `judge` does. It stays where it is.
    fn init(task: *Task, shared: *Shared, judge: *const Judge) Allocator.Error!void {
        const gpa = shared.gpa;
        var cache: ?glob.Set.Cache = switch (judge.matcher) {
            .set => |s| try .init(gpa, s.set, .{}),
            else => null,
        };
        errdefer if (cache) |*own| own.deinit();
        var rules: ?ignore.Stack = if (judge.rules) |stack| stack.sibling(gpa) else null;
        errdefer if (rules) |*own| own.deinit();
        if (rules) |*own| try own.borrow(judge.rules.?);
        task.* = .{ .shared = shared, .cache = cache, .rules = rules, .judge = undefined };
        const matcher: options_mod.Matcher = switch (judge.matcher) {
            .set => |s| .{ .set = .{ .set = s.set, .cache = &task.cache.? } },
            else => judge.matcher,
        };
        task.judge = try judge.fork(matcher, if (task.rules) |*own| own else null);
    }

    /// Frees what it holds, once it runs no more.
    fn deinit(task: *Task, io: Io) void {
        const gpa = task.shared.gpa;
        task.descent.deinit(io, &task.judge);
        if (task.rules) |*own| own.deinit();
        if (task.held) |node| node.release(gpa, io);
        task.standing.deinit(gpa);
        task.line.deinit(gpa);
        // Not handed over, so not yet counted in the node they were found in.
        while (task.children) |child| {
            task.children = child.next;
            child.destroy(gpa, io);
        }
        if (task.node) |node| node.release(gpa, io);
        if (task.batch) |batch| batch.destroy(gpa);
        if (task.cache) |*own| own.deinit();
        task.judge.deinit();
        task.* = undefined;
    }

    /// Reads directories until there is none.
    fn run(task: *Task, io: Io) Io.Cancelable!void {
        task.readAll(io) catch |err| {
            // The group's cancel comes from `deinit`, which asks nothing more.
            // One from elsewhere is told to `next`, which would wait for this task.
            var guard = task.shared.state.acquireUncancelable(io);
            defer guard.deinit(io);
            guard.value().canceled = true;
            task.shared.ready.broadcast(io);
            return err;
        };
    }

    fn readAll(task: *Task, io: Io) Io.Cancelable!void {
        var out_of_memory = false;
        while (try task.advance(io, out_of_memory)) |node| {
            out_of_memory = false;
            task.read(io, node) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                error.OutOfMemory => out_of_memory = true,
            };
        }
    }

    /// Finishes the node read, then takes the last directory found, once there
    /// is one. Null when all are read. Both under one lock: a task keeps
    /// entries of its own only while something is still to be read.
    fn advance(task: *Task, io: Io, out_of_memory: bool) Io.Cancelable!?*Node {
        const shared = task.shared;
        var guard = try shared.state.acquire(io);
        defer guard.deinit(io);
        if (out_of_memory) {
            guard.value().out_of_memory = true;
            shared.ready.broadcast(io);
        }
        if (task.node) |node| task.finish(io, node, guard.value());
        while (true) {
            const state = guard.value();
            const full = reaches(state.batch_bytes, shared.options.waiting_entries);
            if (state.waiting) |node| if (!full) {
                state.waiting = node.next;
                state.waiting_bytes -= node.size();
                node.next = null;
                task.crowded = reaches(state.waiting_bytes, shared.options.waiting_directories);
                task.node = node;
                return node;
            };
            task.queueBatch(io, state);
            if (state.done) return null;
            try wait(&guard, if (state.waiting != null) &shared.room else &shared.work, io);
        }
    }

    /// An error of the directory being read: about a path, for `next` to
    /// return, or one that ends the reading.
    fn fail(task: *Task, err: NextError) (Allocator.Error || Io.Cancelable)!void {
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Canceled => return error.Canceled,
            else => {
                const batch = try task.filling();
                try batch.items.append(task.shared.gpa, .{ .failure = err });
            },
        }
    }

    /// The batch being filled.
    fn filling(task: *Task) Allocator.Error!*Batch {
        if (task.batch) |batch| return batch;
        const batch = try task.shared.gpa.create(Batch);
        batch.* = .{};
        task.batch = batch;
        return batch;
    }

    fn add(task: *Task, entry: Entry) Allocator.Error!void {
        const batch = try task.filling();
        try batch.add(task.shared.gpa, entry, entry.path);
    }

    /// Reads a node, opening it first unless it is the one the walk starts at.
    fn read(task: *Task, io: Io, node: *Node) (Allocator.Error || Io.Cancelable)!void {
        if (node.dir == null) {
            const opened = task.openNode(io, node) catch |err| return task.fail(err);
            if (!opened) return;
        }
        try task.stand(io, node);
        try task.judge.standAt(node.path);
        const dir = node.dir.?.borrow().*;
        const place = &node.place.?;
        var reading: Judge.Reading = .init(dir, place);
        defer reading.deinit(task.shared.gpa);
        while (true) {
            const found = (task.judge.next(io, &reading) catch |err| {
                try task.fail(err);
                continue;
            }) orelse break;
            if (!found.entered) {
                try task.add(found.entry);
            } else if (task.crowded) {
                try task.descend(io, node, found);
            } else {
                try task.keep(node, found);
            }
            if (task.isFull()) try task.handOver(io, node);
        }
    }

    /// Opens a node by its name in the directory above, or where that was closed
    /// from the nearest one still open, name by name. False where it is not to be walked.
    fn openNode(task: *Task, io: Io, node: *Node) NextError!bool {
        const gpa = task.shared.gpa;
        const above = node.above.?;
        try task.judge.standAt(node.path);
        task.line.clearRetainingCapacity();
        var nearest = above;
        while (!nearest.kept) : (nearest = nearest.above.?) try task.line.append(gpa, nearest);
        var from = nearest.dir.?.borrow().*;
        var between: ?aegis.own.Dir = null;
        defer if (between) |*dir| dir.deinit(io);
        while (task.line.pop()) |step| {
            const opened = (try task.judge.openChild(io, from, step.name())) orelse return false;
            if (between) |*dir| dir.deinit(io);
            between = .init(opened);
            from = between.?.borrow().*;
        }
        var dir: aegis.own.Dir = .init((try task.judge.openChild(io, from, node.name())) orelse return false);
        node.place = (try task.judge.settle(io, &dir, &above.place.?, node.name())) orelse return false;
        node.dir = dir.move();
        return task.readRules(io, node);
    }

    /// Reads the ignore files of a node just opened. False where one could not
    /// be, so that its entries would be decided without a rule.
    fn readRules(task: *Task, io: Io, node: *Node) NextError!bool {
        const own = if (task.rules) |*stack| stack else return true;
        node.rules = own.sibling(task.shared.gpa);
        const levels = &node.rules.?;
        levels.addWalked(io, node.dir.?.borrow().*, node.place.?.own orelse node.path) catch |err| {
            try task.judge.failed(.ignore_files, err);
            return false;
        };
        if (levels.skipped().len > 0) {
            var guard = try task.shared.state.acquire(io);
            defer guard.deinit(io);
            try task.shared.rules.?.noteSkipped(levels);
        }
        if (levels.isEmpty()) {
            levels.deinit();
            node.rules = null;
        }
        return true;
    }

    /// Makes the levels on `rules` those of `node` and the nodes above it,
    /// keeping the ones that already are.
    fn stand(task: *Task, io: Io, node: *Node) (Allocator.Error || Io.Cancelable)!void {
        const own = if (task.rules) |*stack| stack else return;
        const gpa = task.shared.gpa;
        task.line.clearRetainingCapacity();
        var at: ?*Node = node;
        while (at) |one| : (at = one.above) if (one.rules != null) try task.line.append(gpa, one);
        std.mem.reverse(*Node, task.line.items);
        const line = task.line.items;
        var same: usize = 0;
        while (same < @min(line.len, task.standing.items.len) and task.standing.items[same].node == line[same]) same += 1;
        if (same < task.standing.items.len) {
            own.popTo(task.standing.items[same].mark);
            task.standing.shrinkRetainingCapacity(same);
        }
        const innermost: ?*Node = if (line.len > 0) line[line.len - 1] else null;
        if (innermost != task.held) {
            var guard = try task.shared.state.acquire(io);
            defer guard.deinit(io);
            if (innermost) |one| one.refs += 1;
            if (task.held) |one| one.release(gpa, io);
            task.held = innermost;
        }
        for (line[same..]) |one| {
            try task.standing.ensureUnusedCapacity(gpa, 1);
            const mark = own.mark();
            try own.borrow(&one.rules.?);
            task.standing.appendAssumeCapacity(.{ .node = one, .mark = mark });
        }
    }

    /// Makes a node of what was found in `node`, its entry first.
    fn keep(task: *Task, node: *Node, found: Judge.Found) Allocator.Error!void {
        const gpa = task.shared.gpa;
        const child = try Node.create(gpa, node, found.entry.path);
        // Not `release`: it holds nothing above it yet.
        errdefer gpa.destroy(child);
        errdefer gpa.free(child.path);
        if (found.returned) {
            if (task.judge.options.contents_first) {
                child.after = found.entry;
                child.after.?.path = child.path;
            } else try task.add(found.entry);
        }
        if (task.last_child) |last| last.next = child else task.children = child;
        task.last_child = child;
        task.children_count += 1;
        task.children_bytes += child.size();
    }

    /// Walks what was found in `node` here, depth first.
    fn descend(task: *Task, io: Io, node: *Node, found: Judge.Found) (Allocator.Error || Io.Cancelable)!void {
        errdefer task.descent.clear(io, &task.judge);
        const first = task.descent.take(io, &task.judge, node.dir.?.borrow().*, &node.place.?, found) catch |err| first: {
            try task.fail(err);
            break :first null;
        };
        if (first) |entry| try task.add(entry);
        while (true) {
            const entry = (task.descent.next(io, &task.judge) catch |err| {
                try task.fail(err);
                continue;
            }) orelse return;
            try task.add(entry);
            if (task.isFull()) try task.handOver(io, node);
        }
    }

    fn isFull(task: *const Task) bool {
        const batch = task.batch orelse return task.children_count >= batch_directories;
        return batch.size() >= batch_bytes or task.children_count >= batch_directories;
    }

    /// Hands over what was found in `node` so far, then waits while too much
    /// waits for `next`.
    fn handOver(task: *Task, io: Io, node: *Node) Io.Cancelable!void {
        const shared = task.shared;
        var guard = try shared.state.acquire(io);
        defer guard.deinit(io);
        task.queueBatch(io, guard.value());
        task.queueChildren(io, node, guard.value());
        while (reaches(guard.value().batch_bytes, shared.options.waiting_entries)) try wait(&guard, &shared.room, io);
        task.crowded = reaches(guard.value().waiting_bytes, shared.options.waiting_directories);
    }

    /// Queues the batch, and takes one to fill again where there is one.
    fn queueBatch(task: *Task, io: Io, state: *State) void {
        const batch = task.batch orelse return;
        if (batch.items.items.len == 0) return;
        state.queue(batch);
        task.batch = state.spare;
        if (state.spare) |spare| {
            state.spare = spare.after;
            spare.after = null;
        }
        task.shared.ready.broadcast(io);
    }

    /// Lets any task take the directories found in `node`, whose entries are
    /// queued. From here on what is below it may be opened from it.
    fn queueChildren(task: *Task, io: Io, node: *Node, state: *State) void {
        const first = task.children orelse return;
        if (!node.decided) {
            node.decided = true;
            // The one the walk starts at is counted, and beside the bound.
            node.kept = state.kept <= task.shared.options.max_open;
            state.kept += @intFromBool(node.kept);
        }
        task.last_child.?.next = state.waiting;
        state.waiting = first;
        state.waiting_bytes += task.children_bytes;
        node.unfinished += task.children_count;
        node.refs += task.children_count;
        if (task.children_count == 1) task.shared.work.signal(io) else task.shared.work.broadcast(io);
        task.children = null;
        task.last_child = null;
        task.children_count = 0;
        task.children_bytes = 0;
    }

    /// Counts a node as read, and with it each one above that has nothing left
    /// below: closes it, then returns it where it comes after its contents.
    fn finish(task: *Task, io: Io, node: *Node, state: *State) void {
        const gpa = task.shared.gpa;
        const contents_first = task.judge.options.contents_first;
        // What it found before it failed is walked no less. Entries that
        // nothing has to come after may wait for more.
        if (task.children != null or contents_first or state.asking or task.isFull()) task.queueBatch(io, state);
        task.queueChildren(io, node, state);
        if (!node.kept) node.close(io);
        var at: ?*Node = node;
        while (at) |done| : (at = done.above) {
            done.unfinished -= 1;
            if (done.unfinished > 0) break;
            if (done.kept) state.kept -= 1;
            done.close(io);
            if (done.after) |entry| task.add(entry) catch |err| switch (err) {
                error.OutOfMemory => state.out_of_memory = true,
            };
            if (done.above == null) state.done = true;
        }
        if (contents_first) task.queueBatch(io, state);
        if (state.done) task.shared.work.broadcast(io);
        if (state.done or state.out_of_memory) task.shared.ready.broadcast(io);
        task.node = null;
        node.release(gpa, io);
    }
};
