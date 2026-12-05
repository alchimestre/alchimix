//! An output stream the mix is written into, routed to one playback device.

const std = @import("std");
const sdl = @import("sdl3-c");

pub const sample_rate = 48000;
pub const channels = 2;

pub const DeviceId = sdl.SDL_AudioDeviceID;
pub const default_playback: DeviceId = sdl.SDL_AUDIO_DEVICE_DEFAULT_PLAYBACK;

pub const Output = struct { id: DeviceId, name: []const u8 };

/// The playback devices SDL sees now. Names are copied into `allocator`.
pub fn outputs(allocator: std.mem.Allocator) []Output {
    if (!sdl.SDL_InitSubSystem(sdl.SDL_INIT_AUDIO)) return &.{};
    var count: c_int = 0;
    const ids = sdl.SDL_GetAudioPlaybackDevices(&count) orelse return &.{};
    defer sdl.SDL_free(ids);
    const list = allocator.alloc(Output, @intCast(count)) catch return &.{};
    var filled: usize = 0;
    for (ids[0..@intCast(count)]) |id| {
        const name = sdl.SDL_GetAudioDeviceName(id) orelse continue;
        const copy = allocator.dupe(u8, std.mem.span(name)) catch continue;
        list[filled] = .{ .id = id, .name = copy };
        filled += 1;
    }
    return list[0..filled];
}

pub const Device = struct {
    stream: ?*sdl.SDL_AudioStream = null,
    /// Logical device the stream plays through; zero while unrouted. Read by
    /// the pump thread, written by the UI thread.
    logical: std.atomic.Value(DeviceId) = .init(0),

    /// Creates the stream, unrouted. Safe to call repeatedly.
    pub fn open(self: *Device) !void {
        if (self.stream != null) return;
        if (!sdl.SDL_InitSubSystem(sdl.SDL_INIT_AUDIO)) return error.AudioInit;

        const spec = sdl.SDL_AudioSpec{
            .format = sdl.SDL_AUDIO_F32,
            .channels = channels,
            .freq = sample_rate,
        };
        self.stream = sdl.SDL_CreateAudioStream(&spec, null) orelse return error.NoAudioDevice;
    }

    /// Moves the stream onto `physical`. The stream itself survives, so the
    /// pump never touches a freed stream and queued audio carries over. SDL
    /// streams are thread-safe, so the pump may keep writing meanwhile. A
    /// failed move leaves the previous route playing.
    pub fn route(self: *Device, physical: DeviceId) !void {
        try self.open();
        const stream = self.stream.?;
        const logical = sdl.SDL_OpenAudioDevice(physical, null);
        if (logical == 0) return error.NoAudioDevice;
        const old = self.logical.load(.acquire);
        sdl.SDL_UnbindAudioStream(stream);
        if (!sdl.SDL_BindAudioStream(logical, stream)) {
            sdl.SDL_CloseAudioDevice(logical);
            if (old != 0) _ = sdl.SDL_BindAudioStream(old, stream);
            return error.NoAudioDevice;
        }
        self.logical.store(logical, .release);
        if (old != 0) sdl.SDL_CloseAudioDevice(old);
    }

    /// Detaches the stream and drops what it held.
    pub fn unroute(self: *Device) void {
        const old = self.logical.swap(0, .acq_rel);
        if (old != 0) sdl.SDL_CloseAudioDevice(old);
        if (self.stream) |stream| _ = sdl.SDL_ClearAudioStream(stream);
    }

    pub fn routed(self: *const Device) bool {
        return self.logical.load(.acquire) != 0;
    }

    pub fn write(self: *Device, samples: []const f32) void {
        const stream = self.stream orelse return;
        const bytes = std.mem.sliceAsBytes(samples);
        _ = sdl.SDL_PutAudioStreamData(stream, bytes.ptr, @intCast(bytes.len));
    }

    /// Queues `bytes` of silence, so a fresh stream starts as far behind as
    /// another stream's runway.
    pub fn writeSilence(self: *Device, bytes: usize) void {
        const stream = self.stream orelse return;
        const zeros: [4096]u8 = @splat(0);
        var left = bytes - bytes % (channels * @sizeOf(f32));
        while (left > 0) {
            const chunk = @min(left, zeros.len);
            _ = sdl.SDL_PutAudioStreamData(stream, &zeros, @intCast(chunk));
            left -= chunk;
        }
    }

    /// Bytes handed to SDL and not yet played. Used to keep the pump ahead.
    pub fn queued(self: *Device) usize {
        const stream = self.stream orelse return 0;
        const bytes = sdl.SDL_GetAudioStreamQueued(stream);
        return if (bytes > 0) @intCast(bytes) else 0;
    }

    pub fn driver(self: *Device) []const u8 {
        _ = self;
        const name = sdl.SDL_GetCurrentAudioDriver() orelse return "";
        return std.mem.span(name);
    }

    pub fn close(self: *Device) void {
        self.unroute();
        if (self.stream) |stream| sdl.SDL_DestroyAudioStream(stream);
        self.stream = null;
    }
};
