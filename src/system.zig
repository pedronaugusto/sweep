//! What a walk asks the system itself, because `std.Io` has no call for it:
//! which file system a directory is on, and Windows' hidden attribute. Each
//! is one short query by an open handle, made on the task that asks, so the
//! handle has to be the system's own: a simulated `std.Io` has no answer
//! here.
const builtin = @import("builtin");
const std = @import("std");
const Io = std.Io;
const windows = std.os.windows;
const linux = std.os.linux;

/// A mounted file system: equal for two directories on the same one.
pub const Device = enum(u64) { _ };

pub const DeviceError = Io.Cancelable || Io.UnexpectedError || error{
    AccessDenied,
    SystemResources,
    InputOutput,
    /// The target has no such number.
    OperationUnsupported,
};

/// The file system `dir` is on.
pub fn device(io: Io, dir: Io.Dir) DeviceError!Device {
    try io.checkCancel();
    return switch (builtin.target.os.tag) {
        .windows => deviceWindows(dir),
        .linux => deviceLinux(dir),
        .wasi => deviceWasi(dir),
        else => if (std.posix.Stat == void) error.OperationUnsupported else devicePosix(dir),
    };
}

fn deviceLinux(dir: Io.Dir) DeviceError!Device {
    var stat = std.mem.zeroes(linux.Statx);
    // The device is filled in whatever is asked for (statx(2)).
    while (true) switch (linux.errno(linux.statx(dir.handle, "", linux.AT.EMPTY_PATH, .{ .INO = true }, &stat))) {
        .SUCCESS => return numbered((@as(u64, stat.dev_major) << 32) | stat.dev_minor),
        .INTR => continue,
        else => |code| return failure(code),
    };
}

fn devicePosix(dir: Io.Dir) DeviceError!Device {
    var stat = std.mem.zeroes(std.posix.Stat);
    while (true) switch (std.posix.errno(std.c.fstat(dir.handle, &stat))) {
        .SUCCESS => {
            const Bits = @Int(.unsigned, @bitSizeOf(@TypeOf(stat.dev)));
            return numbered(@as(Bits, @bitCast(stat.dev))); // safe: the same bits, unsigned; a device number has no order
        },
        .INTR => continue,
        else => |code| return failure(code),
    };
}

fn deviceWasi(dir: Io.Dir) DeviceError!Device {
    var stat = std.mem.zeroes(std.os.wasi.filestat_t);
    return switch (std.os.wasi.fd_filestat_get(dir.handle, &stat)) {
        .SUCCESS => numbered(stat.dev),
        .NOTCAPABLE => error.AccessDenied,
        else => error.Unexpected,
    };
}

fn failure(code: std.posix.E) DeviceError {
    return switch (code) {
        .NOMEM => error.SystemResources,
        .ACCES, .PERM => error.AccessDenied,
        .IO => error.InputOutput,
        else => std.posix.unexpectedErrno(code),
    };
}

fn numbered(number: u64) Device {
    return @fromBackingInt(number);
}

/// `FILE_ID_INFORMATION`: the volume's 64-bit serial number and the file's
/// 128-bit id.
const FileId = extern struct { volume: u64, file: [16]u8 };

/// `FILE_FS_VOLUME_INFORMATION` with room for the label the system writes
/// after it.
const Volume = extern struct { info: windows.FILE.FS_VOLUME_INFORMATION, label: [64]windows.WCHAR };

fn deviceWindows(dir: Io.Dir) DeviceError!Device {
    var status_block = std.mem.zeroes(windows.IO_STATUS_BLOCK);
    var id = std.mem.zeroes(FileId);
    switch (windows.ntdll.NtQueryInformationFile(dir.handle, &status_block, &id, @sizeOf(FileId), .Id)) {
        .SUCCESS => return numbered(id.volume),
        .ACCESS_DENIED => return error.AccessDenied,
        // FAT and some redirectors have no such id: the volume's 32-bit
        // serial number is what there is.
        .INVALID_PARAMETER, .INVALID_INFO_CLASS, .INVALID_DEVICE_REQUEST, .NOT_IMPLEMENTED, .NOT_SUPPORTED => {},
        else => |status| return windows.unexpectedStatus(status),
    }
    var volume = std.mem.zeroes(Volume);
    return switch (windows.ntdll.NtQueryVolumeInformationFile(dir.handle, &status_block, &volume, @sizeOf(Volume), .Volume)) {
        // More than the buffer holds is the label.
        .SUCCESS, .BUFFER_OVERFLOW => numbered(volume.info.VolumeSerialNumber),
        .ACCESS_DENIED => error.AccessDenied,
        else => |status| windows.unexpectedStatus(status),
    };
}

pub const HiddenError = Io.Cancelable || Io.UnexpectedError || error{AccessDenied};

/// Whether Windows marks `name` in `dir` hidden, a link itself and not what
/// it leads to. False on every other system, and for a name that is gone.
pub fn isHidden(io: Io, dir: Io.Dir, name: []const u8) HiddenError!bool {
    if (builtin.target.os.tag != .windows) return false;
    try io.checkCancel();
    // No name is longer, in UTF-16 or in the bytes it takes here.
    var units: [3 * windows.NAME_MAX]windows.WCHAR = undefined;
    if (name.len > units.len) return false;
    const len = std.unicode.wtf8ToWtf16Le(&units, name) catch return false;
    var spelled: windows.UNICODE_STRING = .init(units[0..len]);
    var info = std.mem.zeroes(windows.FILE.BASIC_INFORMATION);
    // Asked by name: opening the file would wait on one another program
    // holds for itself alone.
    return switch (windows.ntdll.NtQueryAttributesFile(&.{ .RootDirectory = dir.handle, .ObjectName = &spelled }, &info)) {
        .SUCCESS => info.FileAttributes.HIDDEN,
        .OBJECT_NAME_NOT_FOUND, .OBJECT_PATH_NOT_FOUND, .OBJECT_NAME_INVALID => false,
        .ACCESS_DENIED => error.AccessDenied,
        else => |status| windows.unexpectedStatus(status),
    };
}
