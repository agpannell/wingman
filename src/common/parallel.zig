//! Bounded CPU work on disjoint ranges through a caller's std.Io provider.

const std = @import("std");

pub const Range = struct { begin: usize, end: usize };

pub const Cancellation = enum {
    /// Checks cancellation before the first output write. Admitted work runs to completion.
    before_work,
    /// Checks cancellation between bounded batches, leaving completed work visible.
    between_batches,
};

/// Visits each index once on success. Work is infallible and accepts disjoint ranges in any order.
/// A null provider runs in the current task. With a provider, the caller admits positive batch and
/// job counts. The borrowed context and provider remain live until all jobs retire.
pub fn run(
    comptime cancellation: Cancellation,
    io: ?std.Io,
    count: usize,
    items_per_batch: usize,
    maximum_jobs: usize,
    context: anytype,
    comptime visit: anytype,
) std.Io.Cancelable!void {
    const provider = io orelse {
        visit(context, .{ .begin = 0, .end = count });
        return;
    };
    try provider.checkCancel();
    if (count == 0) return;
    std.debug.assert(items_per_batch != 0 and maximum_jobs != 0);
    const jobs = @min(maximum_jobs, @max(1, count / items_per_batch));

    if (cancellation == .before_work) {
        if (jobs == 1) {
            visit(context, .{ .begin = 0, .end = count });
            return;
        }
        // The only cancellation point is before publication. Awaiting the committed jobs must leave
        // a newly arrived request pending for the caller's next cancellation point.
        const previous = provider.swapCancelProtection(.blocked);
        defer _ = provider.swapCancelProtection(previous);
        runJobs(
            .before_work,
            provider,
            count,
            items_per_batch,
            jobs,
            context,
            visit,
        ) catch unreachable;
    } else {
        try runJobs(.between_batches, provider, count, items_per_batch, jobs, context, visit);
    }
}

fn runJobs(
    comptime cancellation: Cancellation,
    io: std.Io,
    count: usize,
    items_per_batch: usize,
    jobs: usize,
    context: anytype,
    comptime visit: anytype,
) std.Io.Cancelable!void {
    const Job = struct {
        fn run(
            provider: std.Io,
            state: @TypeOf(context),
            range: Range,
            batch: usize,
            stopped: *std.atomic.Value(bool),
        ) void {
            if (cancellation == .before_work) {
                visit(state, range);
                return;
            }
            var begin = range.begin;
            while (begin < range.end) {
                if (stopped.load(.acquire)) return;
                provider.checkCancel() catch {
                    stopped.store(true, .release);
                    return;
                };
                const end = begin + @min(batch, range.end - begin);
                visit(state, .{ .begin = begin, .end = end });
                begin = end;
            }
        }
    };

    var stopped: std.atomic.Value(bool) = .init(false);
    if (jobs == 1) {
        Job.run(io, context, .{ .begin = 0, .end = count }, items_per_batch, &stopped);
    } else {
        var group: std.Io.Group = .init;
        defer group.cancel(io);
        const base = count / jobs;
        const remainder = count % jobs;
        var begin: usize = 0;
        for (0..jobs) |index| {
            const end = begin + base + @intFromBool(index < remainder);
            group.async(
                io,
                Job.run,
                .{ io, context, Range{ .begin = begin, .end = end }, items_per_batch, &stopped },
            );
            begin = end;
            if (cancellation == .between_batches and stopped.load(.acquire)) break;
        }
        // An inline job can observe the calling task's request. Cancel siblings before awaiting
        // when the request has already been consumed inside that job.
        if (cancellation == .between_batches and stopped.load(.acquire)) {
            group.cancel(io);
        } else {
            try group.await(io);
        }
    }
    if (cancellation == .between_batches) {
        try io.checkCancel();
        if (stopped.load(.acquire)) return error.Canceled;
    }
}

/// Deterministic provider for tests that need cancellation during an inline or queued job.
pub const TestIo = struct {
    order: enum { inline_execution, reverse } = .reverse,
    request_at_submission: ?usize = null,
    requested: bool = false,
    protection: std.Io.CancelProtection = .unblocked,
    submitted: usize = 0,
    retired: usize = 0,
    count: usize = 0,
    pending: [8]Task = undefined,

    const Task = struct {
        context: [128]u8 align(@alignOf(usize)),
        start: *const fn (*const anyopaque) void,
    };

    const vtable: std.Io.VTable = blk: {
        var table = std.Io.failing.vtable.*;
        table.groupAsync = groupAsync;
        table.groupAwait = groupAwait;
        table.groupCancel = groupCancel;
        table.checkCancel = checkCancel;
        table.swapCancelProtection = swapCancelProtection;
        break :blk table;
    };

    pub fn io(self: *TestIo) std.Io {
        return .{ .userdata = self, .vtable = &vtable };
    }

    fn groupAsync(
        pointer: ?*anyopaque,
        group: *std.Io.Group,
        context: []const u8,
        _: std.mem.Alignment,
        start: *const fn (*const anyopaque) void,
    ) void {
        const self: *TestIo = @ptrCast(@alignCast(pointer.?));
        self.submitted += 1;
        if (self.request_at_submission == self.submitted) self.requested = true;
        if (self.order == .inline_execution) {
            start(context.ptr);
            self.retired += 1;
            return;
        }
        const task = &self.pending[self.count];
        @memcpy(task.context[0..context.len], context);
        task.start = start;
        self.count += 1;
        group.token.store(self, .release);
    }

    fn drain(self: *TestIo, group: *std.Io.Group) void {
        while (self.count != 0) {
            self.count -= 1;
            const task = &self.pending[self.count];
            task.start(&task.context);
            self.retired += 1;
        }
        group.token.store(null, .release);
    }

    fn groupAwait(
        pointer: ?*anyopaque,
        group: *std.Io.Group,
        _: *anyopaque,
    ) std.Io.Cancelable!void {
        const self: *TestIo = @ptrCast(@alignCast(pointer.?));
        self.drain(group);
        try checkCancel(pointer);
    }

    fn groupCancel(pointer: ?*anyopaque, group: *std.Io.Group, _: *anyopaque) void {
        const self: *TestIo = @ptrCast(@alignCast(pointer.?));
        self.drain(group);
    }

    fn checkCancel(pointer: ?*anyopaque) std.Io.Cancelable!void {
        const self: *TestIo = @ptrCast(@alignCast(pointer.?));
        if (self.requested and self.protection == .unblocked) {
            self.requested = false;
            return error.Canceled;
        }
    }

    fn swapCancelProtection(
        pointer: ?*anyopaque,
        new: std.Io.CancelProtection,
    ) std.Io.CancelProtection {
        const self: *TestIo = @ptrCast(@alignCast(pointer.?));
        const previous = self.protection;
        self.protection = new;
        return previous;
    }
};

test "range jobs cover each admitted item once and retire out of order" {
    const Work = struct {
        fn visit(visited: []u8, range: Range) void {
            for (visited[range.begin..range.end]) |*count| count.* += 1;
        }
    };
    var visited: [37]u8 = @splat(0);
    var provider: TestIo = .{};
    try run(.between_batches, provider.io(), visited.len, 3, 5, &visited, Work.visit);
    try std.testing.expectEqual(@as([37]u8, @splat(1)), visited);
    try std.testing.expectEqual(5, provider.submitted);
    try std.testing.expectEqual(provider.submitted, provider.retired);
}
