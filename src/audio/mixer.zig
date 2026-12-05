//! The internal mixer.
//!
//! One SDL output stream plays a single mixed signal. Every lane is a decoder
//! process piping `f32le` into a ring buffer, and this file does the summing and
//! the EQ. Lanes therefore share one clock: no player starts before another,
//! and no change to one lane interrupts the rest.

const std = @import("std");
const device_mod = @import("device.zig");
const Track = @import("../domain/track.zig").Track;

/// Low shelf, bell, high shelf, in that order.
pub const band_count = 3;
pub const eq_max_gain_db: f32 = 12;
pub const trim_max_db: f32 = 12;
pub const eq_min_hz: f32 = 40;
pub const eq_max_hz: f32 = 16000;

pub const EqPreset = enum(u2) { none, lpf, hpf, bpf };

pub fn presetEq(preset: EqPreset) EqParams {
    return switch (preset) {
        .none => .{},
        .lpf => .{
            .gain_db = .{ 0, 0, -eq_max_gain_db },
            .freq_hz = .{ 120, 1000, 2000 },
        },
        .hpf => .{
            .gain_db = .{ -eq_max_gain_db, 0, 0 },
            .freq_hz = .{ 200, 1000, 8000 },
        },
        .bpf => .{
            .gain_db = .{ -eq_max_gain_db, eq_max_gain_db, -eq_max_gain_db },
            .freq_hz = .{ 200, 1000, 3000 },
        },
    };
}

/// One band per entry: low shelf, bell, high shelf.
pub const EqParams = struct {
    gain_db: [band_count]f32 = .{ 0, 0, 0 },
    freq_hz: [band_count]f32 = .{ 120, 1000, 8000 },
    q: [band_count]f32 = .{ 0.707, 1.0, 0.707 },

    /// All bands at unity: the mix can skip the biquads entirely.
    pub fn isFlat(self: EqParams) bool {
        for (self.gain_db) |gain| {
            if (@abs(gain) >= 0.01) return false;
        }
        return true;
    }
};

pub const Lane = struct {
    /// Slot identity. A crate may hold the same track twice, so the track id
    /// alone cannot name a lane.
    uid: u64 = 0,
    track: Track,
    /// Where playback starts, in seconds into the track.
    start_s: f64,
    /// Master BPM divided by the track's BPM.
    tempo: f32,
    /// Three-band EQ, applied in place without restarting the decoder.
    eq: EqParams = .{},
    /// Keeps the lane playing and its clock running, but adds no samples.
    muted: bool = false,
    /// Also sent, pre-mute, to the cue output.
    cued: bool = false,
    /// Per-lane gain after the EQ, in dB.
    trim_db: f32 = 0,
    /// Keep the pitch while the tempo changes; otherwise pitch follows speed.
    keylock: bool,
    /// Audio-clock time at which the lane may become audible, so it starts on
    /// a master bar. Zero means as soon as the decoder is ready.
    start_at_ns: i128 = 0,
    /// Forces a decoder restart even when position and tempo look unchanged.
    restart: bool = false,
    /// A bar start the clock has passed is refused rather than joined late;
    /// the transport reschedules it onto the next bar.
    rejoin: bool = false,
};

const sample_rate = device_mod.sample_rate;
const channels = device_mod.channels;
/// Bins drawn across the EQ panel, log-spaced.
pub const spectrum_bins = 32;
/// Analysis window; filled over three pump ticks.
const fft_size = 1024;
/// Ten milliseconds per pump tick.
const tick_frames = sample_rate / 100;
/// Meter fall per pump tick.
const level_decay: f32 = 0.86;
const ring_frames = sample_rate * 2;
pub const max_lanes = 8;
/// Audio buffered before a lane starts playing, 100 ms.
const prefill_frames = sample_rate / 10;
/// The most the pump can have queued: its 100 ms runway plus one 10 ms write.
/// A query reporting more than this cannot be describing our stream, and
/// following it would freeze the playhead.
const max_runway_frames = tick_frames * 11;

/// What the audio side knows about a lane, for a transport that must not guess.
pub const LaneState = union(enum) {
    /// No decoder exists for this track: it never started.
    missing,
    /// The state could not be read without blocking the pump; not a verdict.
    busy,
    /// The decoder is buffering or waiting for its start time.
    pending,
    /// Audio-clock time the lane first produced samples.
    started: i128,
    /// The decoder is gone and its buffer is drained.
    ended,
};

const Biquad = struct {
    b0: f32 = 1,
    b1: f32 = 0,
    b2: f32 = 0,
    a1: f32 = 0,
    a2: f32 = 0,
    z1: f32 = 0,
    z2: f32 = 0,

    fn setBand(self: *Biquad, band: usize, params: EqParams) void {
        const gain_db = std.math.clamp(params.gain_db[band], -24, 24);
        const hz = std.math.clamp(params.freq_hz[band], 20, sample_rate * 0.45);
        const q = std.math.clamp(params.q[band], 0.1, 10);
        const w0 = 2 * std.math.pi * hz / sample_rate;
        const cos = @cos(w0);
        const sin = @sin(w0);
        const a = std.math.pow(f32, 10, gain_db / 40);
        switch (band) {
            // Low shelf and high shelf use S = 1: the steepest slope that
            // still meets the plateau without a resonant overshoot.
            0 => {
                const alpha = sin / 2 * @sqrt(@as(f32, 2));
                const two_sqrt_a_alpha = 2 * @sqrt(a) * alpha;
                const a_plus = a + 1;
                const a_minus = a - 1;
                self.setCoefficients(
                    a * (a_plus - a_minus * cos + two_sqrt_a_alpha),
                    2 * a * (a_minus - a_plus * cos),
                    a * (a_plus - a_minus * cos - two_sqrt_a_alpha),
                    a_plus + a_minus * cos + two_sqrt_a_alpha,
                    -2 * (a_minus + a_plus * cos),
                    a_plus + a_minus * cos - two_sqrt_a_alpha,
                );
            },
            1 => {
                const alpha = sin / (2 * q);
                self.setCoefficients(
                    1 + alpha * a,
                    -2 * cos,
                    1 - alpha * a,
                    1 + alpha / a,
                    -2 * cos,
                    1 - alpha / a,
                );
            },
            else => {
                const alpha = sin / 2 * @sqrt(@as(f32, 2));
                const two_sqrt_a_alpha = 2 * @sqrt(a) * alpha;
                const a_plus = a + 1;
                const a_minus = a - 1;
                self.setCoefficients(
                    a * (a_plus + a_minus * cos + two_sqrt_a_alpha),
                    -2 * a * (a_minus + a_plus * cos),
                    a * (a_plus + a_minus * cos - two_sqrt_a_alpha),
                    a_plus - a_minus * cos + two_sqrt_a_alpha,
                    2 * (a_minus - a_plus * cos),
                    a_plus - a_minus * cos - two_sqrt_a_alpha,
                );
            },
        }
    }

    fn setCoefficients(self: *Biquad, b0: f32, b1: f32, b2: f32, a0: f32, a1: f32, a2: f32) void {
        self.b0 = b0 / a0;
        self.b1 = b1 / a0;
        self.b2 = b2 / a0;
        self.a1 = a1 / a0;
        self.a2 = a2 / a0;
    }

    /// Magnitude response at `hz`, in dB, for drawing the curve.
    fn responseDb(self: *const Biquad, hz: f32) f32 {
        const clamped = std.math.clamp(hz, 1, sample_rate * 0.49);
        const w = 2 * std.math.pi * clamped / sample_rate;
        const cos1 = @cos(w);
        const sin1 = @sin(w);
        const cos2 = @cos(2 * w);
        const sin2 = @sin(2 * w);
        const num_re = self.b0 + self.b1 * cos1 + self.b2 * cos2;
        const num_im = -(self.b1 * sin1 + self.b2 * sin2);
        const den_re = 1 + self.a1 * cos1 + self.a2 * cos2;
        const den_im = -(self.a1 * sin1 + self.a2 * sin2);
        const num = @sqrt(num_re * num_re + num_im * num_im);
        const den = @sqrt(den_re * den_re + den_im * den_im);
        return 20 * @log10(@max(num / den, 1e-6));
    }

    fn process(self: *Biquad, input: f32) f32 {
        const out = self.b0 * input + self.z1;
        self.z1 = self.b1 * input - self.a1 * out + self.z2;
        self.z2 = self.b2 * input - self.a2 * out;
        return out;
    }
};

/// Combined magnitude of the three bands at `hz`, in dB.
pub fn responseDb(params: EqParams, hz: f32) f32 {
    var total: f32 = 0;
    for (0..band_count) |band| {
        var bq: Biquad = .{};
        bq.setBand(band, params);
        total += bq.responseDb(hz);
    }
    return total;
}

fn trimGain(db: f32) f32 {
    return std.math.pow(f32, 10, db / 20);
}

fn processBands(bands: *[band_count]Biquad, sample: f32) f32 {
    var out = sample;
    for (bands) |*bq| out = bq.process(out);
    return out;
}

const Complex = struct { re: f32, im: f32 };

fn fft(buffer: []Complex) void {
    const n = buffer.len;
    var reversed: usize = 0;
    for (1..n) |i| {
        var bit = n >> 1;
        while (reversed & bit != 0) : (bit >>= 1) reversed ^= bit;
        reversed ^= bit;
        if (i < reversed) std.mem.swap(Complex, &buffer[i], &buffer[reversed]);
    }
    var len: usize = 2;
    while (len <= n) : (len <<= 1) {
        const step = -2 * std.math.pi / @as(f32, @floatFromInt(len));
        const root = Complex{ .re = @cos(step), .im = @sin(step) };
        var start: usize = 0;
        while (start < n) : (start += len) {
            var w = Complex{ .re = 1, .im = 0 };
            for (0..len / 2) |k| {
                const u = buffer[start + k];
                const v = buffer[start + k + len / 2];
                const vr = v.re * w.re - v.im * w.im;
                const vi = v.re * w.im + v.im * w.re;
                buffer[start + k] = .{ .re = u.re + vr, .im = u.im + vi };
                buffer[start + k + len / 2] = .{ .re = u.re - vr, .im = u.im - vi };
                w = .{ .re = w.re * root.re - w.im * root.im, .im = w.re * root.im + w.im * root.re };
            }
        }
    }
}

/// Lower edge of a drawn spectrum band, in Hz.
pub fn spectrumFreq(band: usize) f32 {
    return eq_min_hz * std.math.pow(f32, eq_max_hz / eq_min_hz, @as(f32, @floatFromInt(band)) / spectrum_bins);
}

fn pushSpectrum(slot: *Slot, sample: f32) void {
    slot.fft_window[slot.fft_fill] = sample;
    slot.fft_fill += 1;
    if (slot.fft_fill < fft_size) return;
    slot.fft_fill = 0;
    computeSpectrum(slot);
}

fn computeSpectrum(slot: *Slot) void {
    var buffer: [fft_size]Complex = undefined;
    const last = @as(f32, @floatFromInt(fft_size - 1));
    for (0..fft_size) |i| {
        const phase = 2 * std.math.pi * @as(f32, @floatFromInt(i)) / last;
        buffer[i] = .{ .re = slot.fft_window[i] * (0.5 - 0.5 * @cos(phase)), .im = 0 };
    }
    fft(&buffer);
    const bin_hz = @as(f32, sample_rate) / fft_size;
    for (0..spectrum_bins) |band| {
        const low = spectrumFreq(band) / bin_hz;
        const high = spectrumFreq(band + 1) / bin_hz;
        var first: usize = @intFromFloat(low);
        var end: usize = @intFromFloat(high);
        first = @min(first, fft_size / 2 - 1);
        end = @min(@max(end, first + 1), fft_size / 2);
        var peak: f32 = 0;
        for (first..end) |bin| {
            const re = buffer[bin].re;
            const im = buffer[bin].im;
            peak = @max(peak, @sqrt(re * re + im * im));
        }
        const magnitude = peak / (@as(f32, fft_size) / 2);
        const db = 20 * @log10(@max(magnitude, 1e-5));
        const value = std.math.clamp((db + 80) / 80, 0, 1);
        slot.spectrum[band] = @max(value, slot.spectrum[band] * 0.86);
    }
}

const Slot = struct {
    active: bool = false,
    uid: u64 = 0,
    track_id: u64 = 0,
    start_s: f64 = -1,
    tempo: f32 = 1,
    keylock: bool = true,
    muted: bool = false,
    cued: bool = false,
    eq: EqParams = .{},
    /// Bands changed; recompute the shared coefficients before the next block.
    eq_dirty: bool = false,
    trim_db: f32 = 0,
    /// Post-trim peak of the last block, decayed once per pump tick.
    level: f32 = 0,
    child: ?std.process.Child = null,
    /// Decoder stdout, nonblocking, drained by the pump thread.
    file: ?std.Io.File = null,
    quit: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    ring: []f32 = &.{},
    head: usize = 0,
    tail: usize = 0,
    /// Channel of the next sample, so a split read keeps frame alignment.
    channel_cursor: usize = 0,
    biquads: [channels][band_count]Biquad = @splat(@splat(.{})),
    fft_window: [fft_size]f32 = @splat(0),
    fft_fill: usize = 0,
    /// Smoothed 0..1 energy per log band, read by the EQ panel.
    spectrum: [spectrum_bins]f32 = @splat(0),
    /// False until the decoder has buffered enough to start cleanly. A lane
    /// that starts mid-stream is offset from every other lane.
    ready: bool = false,
    /// Audio-clock time this lane first produced samples.
    started_ns: i128 = 0,
    /// True once this lane produced its first sample; audio time zero is a
    /// valid start, so this cannot be a sentinel.
    started: bool = false,
    /// Absolute audio-clock time the lane may become audible.
    start_at_ns: i128 = 0,
    rejoin: bool = false,
};

pub const Mixer = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    device: device_mod.Device = .{},
    /// The headphone output; unrouted until a cue device is chosen.
    cue: device_mod.Device = .{},
    slots: [max_lanes]Slot = undefined,
    /// A lane's next decoder pass, staged beside the active pass until it has
    /// enough samples and its scheduled boundary is still in this audio block.
    incoming: [max_lanes]Slot = undefined,
    thread: ?std.Thread = null,
    /// Set by shutdown: no pump may start again after the device is closed.
    closed: bool = false,
    running: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// Frames actually written to the device, the transport's clock.
    clock_frames: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    out: []f32 = &.{},
    cue_out: []f32 = &.{},
    /// A fresh start holds the mix until every lane in the batch has its
    /// prefill, so lanes cannot begin tens of milliseconds apart.
    gate: bool = false,

    pub fn init(allocator: std.mem.Allocator, io: std.Io) Mixer {
        var self = Mixer{
            .allocator = allocator,
            .io = io,
            .out = allocator.alloc(f32, tick_frames * channels) catch &.{},
            .cue_out = allocator.alloc(f32, tick_frames * channels) catch &.{},
        };
        for (&self.slots) |*slot| slot.* = .{};
        for (&self.slots) |*slot| {
            slot.ring = allocator.alloc(f32, ring_frames * channels) catch break;
        }
        for (&self.incoming) |*slot| slot.* = .{};
        for (&self.incoming) |*slot| {
            slot.ring = allocator.alloc(f32, ring_frames * channels) catch break;
        }
        return self;
    }

    /// Stops the pump and closes the device. Has to run before the window
    /// backend shuts SDL down: SDL frees the stream itself, and the pump
    /// queries it from its own thread.
    pub fn shutdown(self: *Mixer) void {
        self.closed = true;
        self.running.store(false, .release);
        if (self.thread) |thread| thread.join();
        self.thread = null;
        self.device.close();
        self.cue.close();
    }

    pub fn deinit(self: *Mixer) void {
        self.shutdown();
        self.stop();
        for (&self.slots) |*slot| {
            if (slot.ring.len > 0) self.allocator.free(slot.ring);
        }
        for (&self.incoming) |*slot| {
            if (slot.ring.len > 0) self.allocator.free(slot.ring);
        }
        if (self.out.len > 0) self.allocator.free(self.out);
        if (self.cue_out.len > 0) self.allocator.free(self.cue_out);
        self.* = undefined;
    }

    /// Replaces the set of playing lanes. Lanes already playing keep their
    /// decoder unless their position or tempo changed; EQ changes are applied
    /// in place.
    pub fn play(self: *Mixer, lanes: []const Lane) void {
        if (self.closed) return;
        self.ensureThread();
        if (!self.device.routed()) self.device.route(device_mod.default_playback) catch return;

        self.mutex.lockUncancelable(self.io);
        self.applyBatch(lanes);
        self.mutex.unlock(self.io);
    }

    /// Moves the master mix onto another playback device.
    pub fn setOutput(self: *Mixer, physical: device_mod.DeviceId) !void {
        if (self.closed) return;
        try self.device.route(physical);
    }

    /// Sends the cued lane to `physical`, or nowhere when null.
    pub fn setCueOutput(self: *Mixer, physical: ?device_mod.DeviceId) !void {
        if (self.closed) return;
        const id = physical orelse return self.cue.unroute();
        try self.cue.route(id);
    }

    fn applyBatch(self: *Mixer, lanes: []const Lane) void {
        const batch = lanes[0..@min(lanes.len, max_lanes)];
        var used: [max_lanes]bool = @splat(false);
        var targets: [max_lanes]?usize = @splat(null);
        for (batch, 0..) |lane, lane_index| {
            for (&self.slots, 0..) |*slot, index| {
                if (used[index] or !slot.active or slot.uid != lane.uid) continue;
                used[index] = true;
                targets[lane_index] = index;
                break;
            }
        }
        for (used, 0..) |is_used, index| {
            if (is_used) continue;
            self.releaseLane(index);
        }

        var restarted_count: usize = 0;
        for (batch, 0..) |lane, lane_index| {
            const index = targets[lane_index] orelse self.claimFreeSlot(&used) orelse continue;
            if (self.applyAt(index, lane) == .in_place) restarted_count += 1;
        }

        var active_count: usize = 0;
        for (&self.slots) |*slot| {
            if (slot.active) active_count += 1;
        }
        if (active_count > 0 and restarted_count >= active_count) self.gate = true;
    }

    fn claimFreeSlot(self: *Mixer, used: *[max_lanes]bool) ?usize {
        for (&self.slots, 0..) |*slot, index| {
            if (used[index] or slot.active) continue;
            used[index] = true;
            return index;
        }
        return null;
    }

    fn framesToNs(frames: u64) i128 {
        const ns = @as(u128, frames) * 1_000_000_000 / sample_rate;
        return @intCast(ns);
    }

    pub fn stop(self: *Mixer) void {
        self.mutex.lockUncancelable(self.io);
        for (0..max_lanes) |index| self.releaseLane(index);
        self.gate = false;
        self.mutex.unlock(self.io);
    }

    fn releaseLane(self: *Mixer, index: usize) void {
        const slot = &self.slots[index];
        if (slot.active) {
            self.beginRelease(slot);
            self.endRelease(slot);
        }
        const incoming = &self.incoming[index];
        if (incoming.active) {
            self.beginRelease(incoming);
            self.endRelease(incoming);
        }
    }

    /// Audio-clock time: how much audio has actually been handed to the
    /// device. Scheduling runs on this, not on a wall clock or a guessed
    /// decoder delay.
    pub fn nowNs(self: *const Mixer) i128 {
        return framesToNs(self.clock_frames.load(.monotonic));
    }

    /// Position of the sample leaving the device now. The pump keeps a runway
    /// queued so a late wake-up cannot click, so this trails `nowNs` by the
    /// queue: the picture follows this or it runs ahead of the speakers.
    pub fn audibleNs(self: *Mixer) i128 {
        const written = self.clock_frames.load(.monotonic);
        const queued_bytes = self.device.queued();
        return framesToNs(heardFrames(written, queued_bytes));
    }

    /// Reports what a lane's decoder is doing. Lock-free callers get `pending`
    /// rather than a wrong answer.
    pub fn laneState(self: *Mixer, uid: u64) LaneState {
        if (!self.mutex.tryLock()) return .busy;
        defer self.mutex.unlock(self.io);

        for (&self.slots, &self.incoming) |*slot, *incoming| {
            if (incoming.active and incoming.uid == uid) return .pending;
            if (!slot.active or slot.uid != uid) continue;
            if (decoderEnded(slot)) return .ended;
            if (slot.started) return .{ .started = slot.started_ns };
            return .pending;
        }
        return .missing;
    }

    /// Copies the smoothed spectrum of one lane into `out`. Never blocks the
    /// pump: a busy mix leaves the previous frame's bars on screen.
    pub fn spectrum(self: *Mixer, uid: u64, out: []f32) void {
        @memset(out, 0);
        if (!self.mutex.tryLock()) return;
        defer self.mutex.unlock(self.io);
        for (&self.slots) |*slot| {
            if (!slot.active or slot.uid != uid) continue;
            const count = @min(out.len, spectrum_bins);
            @memcpy(out[0..count], slot.spectrum[0..count]);
            return;
        }
    }

    /// The lane's post-trim peak level, 0..1, with the pump's decay applied.
    pub fn level(self: *Mixer, uid: u64) f32 {
        if (!self.mutex.tryLock()) return 0;
        defer self.mutex.unlock(self.io);
        for (&self.slots) |*slot| {
            if (!slot.active or slot.uid != uid) continue;
            return slot.level;
        }
        return 0;
    }

    fn ensureThread(self: *Mixer) void {
        if (self.closed or self.thread != null) return;
        self.running.store(true, .release);
        self.thread = std.Thread.spawn(.{}, pumpMain, .{self}) catch null;
    }

    const Applied = enum {
        /// Nothing changed: the lane keeps decoding.
        none,
        /// The decoder was restarted now, which needs the joint start gate.
        in_place,
        /// The next pass decodes beside the current one until its start time.
        staged,
    };

    fn updateSettings(slot: *Slot, lane: Lane) void {
        slot.eq = lane.eq;
        slot.eq_dirty = true;
        slot.muted = lane.muted;
        slot.cued = lane.cued;
        slot.trim_db = lane.trim_db;
    }

    /// A start scheduled ahead of the clock is staged while its decoder fills.
    /// The active pass changes only when every pass for that sample is ready.
    fn applyAt(self: *Mixer, index: usize, lane: Lane) Applied {
        const slot = &self.slots[index];
        const incoming = &self.incoming[index];
        updateSettings(slot, lane);
        if (slot.active and !lane.restart and incoming.active and sameStream(incoming, lane)) {
            updateSettings(incoming, lane);
            incoming.start_at_ns = lane.start_at_ns;
            return .staged;
        }

        if (!lane.restart and slot.active and sameStream(slot, lane)) {
            if (!slot.started) {
                slot.start_at_ns = lane.start_at_ns;
                slot.rejoin = lane.rejoin;
            }
            if (incoming.active) {
                self.beginRelease(incoming);
                self.endRelease(incoming);
            }
            return .none;
        }

        if (slot.active and lane.start_at_ns > self.nowNs()) {
            if (incoming.active) {
                self.beginRelease(incoming);
                self.endRelease(incoming);
            }
            self.start(incoming, lane);
            if (!incoming.active) failStaged(incoming, lane);
            return .staged;
        }

        if (incoming.active) {
            self.beginRelease(incoming);
            self.endRelease(incoming);
        }
        self.beginRelease(slot);
        self.endRelease(slot);
        self.start(slot, lane);
        return .in_place;
    }

    fn sameStream(slot: *const Slot, lane: Lane) bool {
        return slot.uid == lane.uid and
            slot.track_id == lane.track.id and
            @abs(slot.start_s - lane.start_s) < 0.001 and
            @abs(slot.tempo - lane.tempo) < 0.0005 and
            slot.keylock == lane.keylock;
    }

    /// A replacement that cannot decode still takes over at the shared
    /// boundary, so its lane ends with its peers' switch instead of keeping
    /// the old tempo.
    fn failStaged(incoming: *Slot, lane: Lane) void {
        incoming.* = .{
            .ring = incoming.ring,
            .active = true,
            .uid = lane.uid,
            .track_id = lane.track.id,
            .start_s = lane.start_s,
            .tempo = lane.tempo,
            .keylock = lane.keylock,
            .start_at_ns = lane.start_at_ns,
        };
    }

    const one_sample_ns: i128 = (1_000_000_000 + sample_rate - 1) / sample_rate;

    fn isExpired(now: i128, start_at_ns: i128) bool {
        return start_at_ns != 0 and start_at_ns < now - one_sample_ns;
    }

    fn stagedOffset(now: i128, start_at_ns: i128, frames: usize, block_end: i128) ?usize {
        if (start_at_ns > block_end) return null;
        if (start_at_ns < now - one_sample_ns) return null;
        const offset = startOffset(now, start_at_ns, frames);
        if (offset >= frames) return null;
        return offset;
    }

    fn decoderEnded(slot: *const Slot) bool {
        return slot.file == null and slot.head == slot.tail;
    }

    fn readyStaged(self: *Mixer, now: i128, frames: usize, block_end: i128) [max_lanes]?usize {
        var handoff_at: [max_lanes]?usize = @splat(null);
        var offsets: [max_lanes]?usize = @splat(null);
        for (&self.incoming, 0..) |*candidate, index| {
            if (!candidate.active) continue;
            offsets[index] = stagedOffset(now, candidate.start_at_ns, frames, block_end);
        }
        for (offsets, 0..) |maybe_offset, index| {
            const offset = maybe_offset orelse continue;
            const ready = for (0..index) |earlier| {
                if (offsets[earlier] == offset) break handoff_at[earlier] != null;
            } else self.groupReady(offset, now, frames, block_end);
            if (ready) handoff_at[index] = offset;
        }
        return handoff_at;
    }

    /// A decoder that already failed counts as ready: its lane retires at the
    /// boundary with the others.
    fn stagedPeerReady(peer: *const Slot) bool {
        if (decoderEnded(peer)) return true;
        const buffered = bufferedFrames(peer);
        return buffered != 0 and (buffered >= prefill_frames or peer.file == null);
    }

    fn groupReady(self: *Mixer, offset: usize, now: i128, frames: usize, block_end: i128) bool {
        for (&self.incoming) |*peer| {
            if (!peer.active) continue;
            const peer_offset = stagedOffset(now, peer.start_at_ns, frames, block_end) orelse continue;
            if (peer_offset == offset and !stagedPeerReady(peer)) return false;
        }
        for (&self.slots, &self.incoming) |*peer, *replacement| {
            if (!peer.active or peer.started or replacement.active) continue;
            const peer_offset = stagedOffset(now, peer.start_at_ns, frames, block_end) orelse continue;
            if (peer_offset == offset and !stagedPeerReady(peer)) return false;
        }
        return true;
    }

    fn joinReady(self: *Mixer, slot: *const Slot, now: i128, frames: usize, block_end: i128) bool {
        for (&self.incoming) |*candidate| {
            if (!candidate.active) continue;
            if (candidate.start_at_ns != slot.start_at_ns) continue;
            const offset = stagedOffset(now, slot.start_at_ns, frames, block_end) orelse return false;
            return self.groupReady(offset, now, frames, block_end);
        }
        return true;
    }

    fn promoteStaged(self: *Mixer, handoff_at: *const [max_lanes]?usize, offset: usize) void {
        for (&self.slots, &self.incoming, 0..) |*slot, *incoming, index| {
            const handoff = handoff_at[index] orelse continue;
            if (handoff != offset) continue;
            const ring = slot.ring;
            if (slot.active) {
                self.beginRelease(slot);
                self.endRelease(slot);
            }
            slot.* = incoming.*;
            incoming.* = .{ .ring = ring };
        }
    }

    fn start(self: *Mixer, slot: *Slot, lane: Lane) void {
        if (lane.track.file_path.len == 0) return;
        if (slot.ring.len == 0) return;

        var argv: std.ArrayListUnmanaged([]const u8) = .empty;
        defer argv.deinit(self.allocator);

        var owned: std.ArrayListUnmanaged([]const u8) = .empty;
        defer {
            for (owned.items) |text| self.allocator.free(text);
            owned.deinit(self.allocator);
        }

        const start_arg = std.fmt.allocPrint(self.allocator, "{d:.3}", .{lane.start_s}) catch return;
        owned.append(self.allocator, start_arg) catch return;

        const ratio = std.math.clamp(lane.tempo, 0.5, 2.0);
        const chain = if (lane.keylock)
            std.fmt.allocPrint(self.allocator, "atempo={d:.4}", .{ratio}) catch return
        else
            std.fmt.allocPrint(self.allocator, "asetrate={d:.0},aresample={d}", .{ 44100 * ratio, sample_rate }) catch return;
        owned.append(self.allocator, chain) catch return;

        const rate = std.fmt.allocPrint(self.allocator, "{d}", .{sample_rate}) catch return;
        owned.append(self.allocator, rate) catch return;

        // A zero seek still makes ffmpeg seek, and MP3 seek granularity shifts
        // the audio by more than a millisecond. Start at the file head instead.
        argv.appendSlice(self.allocator, &.{
            "ffmpeg", "-hide_banner", "-loglevel", "error",
        }) catch return;
        if (lane.start_s > 0.001) {
            argv.appendSlice(self.allocator, &.{ "-ss", start_arg }) catch return;
        }
        argv.appendSlice(self.allocator, &.{
            "-i",  lane.track.file_path, "-af", chain,
            "-f",  "f32le",              "-ac", "2",
            "-ar", rate,                 "-",
        }) catch return;

        _ = &argv;
        const child = std.process.spawn(self.io, .{
            .argv = argv.items,
            .stdin = .ignore,
            .stdout = .pipe,
            .stderr = .inherit,
        }) catch return;

        slot.active = true;
        slot.uid = lane.uid;
        slot.track_id = lane.track.id;
        slot.start_s = lane.start_s;
        slot.tempo = lane.tempo;
        slot.keylock = lane.keylock;
        slot.eq = lane.eq;
        slot.eq_dirty = true;
        slot.muted = lane.muted;
        slot.cued = lane.cued;
        slot.trim_db = lane.trim_db;
        slot.level = 0;
        slot.head = 0;
        slot.tail = 0;
        slot.channel_cursor = 0;
        slot.ready = false;
        slot.started = false;
        slot.start_at_ns = lane.start_at_ns;
        slot.rejoin = lane.rejoin;
        slot.fft_fill = 0;
        @memset(&slot.spectrum, 0);
        for (&slot.biquads) |*channel| {
            for (channel) |*bq| bq.* = .{};
        }
        slot.quit.store(false, .release);
        slot.child = child;
        const pipe = child.stdout orelse {
            self.beginRelease(slot);
            self.endRelease(slot);
            return;
        };
        // The descriptor itself must be nonblocking: the Io layer reads it
        // directly, and a blocking read there stalls the whole pump.
        _ = std.c.fcntl(pipe.handle, 4, @as(c_int, 0x0004));
        slot.file = .{ .handle = pipe.handle, .flags = .{ .nonblocking = true } };
    }

    fn beginRelease(self: *Mixer, slot: *Slot) void {
        slot.active = false;
        slot.quit.store(true, .release);
        slot.file = null;
        if (slot.child) |*child| {
            if (child.id) |pid| std.posix.kill(pid, std.posix.SIG.KILL) catch {};
            _ = child.wait(self.io) catch {};
        }
    }

    fn endRelease(_: *Mixer, slot: *Slot) void {
        slot.child = null;
        slot.head = 0;
        slot.tail = 0;
        slot.channel_cursor = 0;
        slot.started = false;
        slot.fft_fill = 0;
        slot.level = 0;
        @memset(&slot.spectrum, 0);
    }

    /// Moves what the decoder produced into the lane's ring, then stops at
    /// WouldBlock. Runs on the pump thread with the lock held.
    fn drain(self: *Mixer, slot: *Slot) void {
        var buffer: [32768]u8 align(@alignOf(f32)) = undefined;
        const file = slot.file orelse return;

        while (true) {
            const free = freeFrames(slot);
            if (free == 0) return;

            // Never read more than the ring can hold: a read larger than the
            // free space would drop the overflow and granularise the audio.
            const max_frames: usize = buffer.len / (channels * @sizeOf(f32));
            const frames_to_read: usize = if (free < max_frames) free else max_frames;
            const want: usize = frames_to_read * channels * @sizeOf(f32);

            const count = file.readStreaming(self.io, &.{buffer[0..want]}) catch |err| {
                switch (err) {
                    error.WouldBlock => return,
                    else => {
                        slot.file = null;
                        return;
                    },
                }
            };
            if (count == 0) {
                slot.file = null;
                return;
            }

            const samples: []const f32 = @as([*]const f32, @ptrCast(@alignCast(&buffer)))[0 .. count / @sizeOf(f32)];
            for (samples) |sample| {
                slot.ring[slot.head * channels + slot.channel_cursor] = sample;
                if (slot.channel_cursor + 1 == channels) {
                    slot.channel_cursor = 0;
                    slot.head = (slot.head + 1) % ring_frames;
                } else {
                    slot.channel_cursor += 1;
                }
            }
        }
    }

    fn bufferedFrames(slot: *const Slot) usize {
        return (slot.head + ring_frames - slot.tail) % ring_frames;
    }

    /// Frames of silence before a scheduled start falls inside this block.
    fn startOffset(now: i128, start_at_ns: i128, frames: usize) usize {
        if (start_at_ns <= now) return 0;
        const delta = start_at_ns - now;
        const offset: usize = @intFromFloat(@as(f64, @floatFromInt(delta)) * sample_rate / 1_000_000_000);
        return @min(offset, frames);
    }

    fn freeFrames(slot: *const Slot) usize {
        const occupied = (slot.head + ring_frames - slot.tail) % ring_frames;
        return ring_frames - 1 - occupied;
    }

    /// Mixes `frames` frames of every audible lane into `out`.
    fn mixFrames(self: *Mixer, frames: usize, now: i128) void {
        @memset(self.out[0 .. frames * channels], 0);
        @memset(self.cue_out[0 .. frames * channels], 0);
        if (frames == 0) return;

        const block_ns: i128 = @intFromFloat(@as(f64, @floatFromInt(frames)) * 1_000_000_000 / sample_rate);
        const block_end = horizon(now, block_ns);
        if (self.gate) {
            for (&self.slots) |*slot| {
                if (slot.active and slot.file != null and bufferedFrames(slot) < prefill_frames) return;
            }
            self.gate = false;
        }

        var handoff_at = self.readyStaged(now, frames, block_end);
        var range_start: usize = 0;
        var decay_levels = true;
        while (true) {
            var next_offset: ?usize = null;
            for (handoff_at) |maybe_offset| {
                const offset = maybe_offset orelse continue;
                if (offset < range_start) continue;
                if (next_offset) |current| {
                    if (offset < current) next_offset = offset;
                } else {
                    next_offset = offset;
                }
            }

            const offset = next_offset orelse {
                self.mixActiveRange(range_start, frames, frames, now, block_end, &decay_levels);
                break;
            };
            self.mixActiveRange(range_start, offset, frames, now, block_end, &decay_levels);
            self.promoteStaged(&handoff_at, offset);
            for (&handoff_at) |*maybe_offset| {
                if (maybe_offset.*) |scheduled| {
                    if (scheduled == offset) maybe_offset.* = null;
                }
            }
            range_start = offset;
        }

        for (self.out[0 .. frames * channels], self.cue_out[0 .. frames * channels]) |*sample, *cue_sample| {
            sample.* = std.math.clamp(sample.*, -0.98, 0.98);
            cue_sample.* = std.math.clamp(cue_sample.*, -0.98, 0.98);
        }
    }

    fn mixActiveRange(
        self: *Mixer,
        range_start: usize,
        range_end: usize,
        frames: usize,
        now: i128,
        block_end: i128,
        decay_levels: *bool,
    ) void {
        if (range_start >= range_end) return;
        for (&self.slots) |*slot| {
            self.mixSlotRange(slot, range_start, range_end, frames, now, block_end, decay_levels.*);
        }
        decay_levels.* = false;
    }

    fn mixSlotRange(
        self: *Mixer,
        slot: *Slot,
        range_start: usize,
        range_end: usize,
        frames: usize,
        now: i128,
        block_end: i128,
        decay_level: bool,
    ) void {
        if (!slot.active or slot.start_at_ns > block_end) return;
        if (!slot.started and slot.rejoin and isExpired(now, slot.start_at_ns)) return;
        if (!slot.ready) {
            if (bufferedFrames(slot) < prefill_frames and slot.file != null) return;
            slot.ready = true;
        }
        if (!slot.started and !self.joinReady(slot, now, frames, block_end)) return;
        if (slot.muted and !slot.cued) @memset(&slot.spectrum, 0);
        if (decay_level) slot.level *= level_decay;
        if (slot.head == slot.tail) return;

        var first_frame = range_start;
        if (!slot.started and slot.start_at_ns > now) {
            first_frame = @max(first_frame, startOffset(now, slot.start_at_ns, frames));
        }
        if (first_frame >= range_end) return;
        if (!slot.started) {
            slot.started = true;
            const offset_ns: i128 = @intFromFloat(@as(f64, @floatFromInt(first_frame)) * 1_000_000_000 / sample_rate);
            slot.started_ns = now + offset_ns;
        }
        const peak = self.mixSlotSamples(slot, first_frame, range_end);
        slot.level = @max(peak, slot.level);
    }

    fn mixSlotSamples(self: *Mixer, slot: *Slot, first_frame: usize, range_end: usize) f32 {
        const flat = slot.eq.isFlat();
        if (!flat and slot.eq_dirty) {
            slot.eq_dirty = false;
            for (&slot.biquads) |*channel| {
                for (channel, 0..) |*bq, band| bq.setBand(band, slot.eq);
            }
        }
        const gain = trimGain(slot.trim_db);
        var peak: f32 = 0;
        var frame = first_frame;
        while (frame < range_end and slot.tail != slot.head) : (frame += 1) {
            if (slot.muted and !slot.cued) {
                slot.tail = (slot.tail + 1) % ring_frames;
                continue;
            }
            var mono: f32 = 0;
            for (0..channels) |channel| {
                const dry = slot.ring[slot.tail * channels + channel];
                const shaped = if (flat) dry else processBands(&slot.biquads[channel], dry);
                const sample = shaped * gain;
                peak = @max(peak, @abs(sample));
                if (!slot.muted) self.out[frame * channels + channel] += sample;
                if (slot.cued) self.cue_out[frame * channels + channel] += sample;
                mono += sample;
            }
            pushSpectrum(slot, mono / channels);
            slot.tail = (slot.tail + 1) % ring_frames;
        }
        return peak;
    }

    /// Renders the same pipeline to a raw f32le file with no audio device, so
    /// the mix can be compared against a reference render.
    pub fn render(self: *Mixer, lanes: []const Lane, seconds: f64, out: std.Io.File) !void {
        self.releaseAll();
        defer self.releaseAll();
        for (lanes, 0..) |lane, index| {
            if (index >= max_lanes) break;
            self.start(&self.slots[index], lane);
            if (!self.slots[index].active) return error.DecoderFailed;
        }

        const total: usize = @intFromFloat(seconds * sample_rate);
        var written: usize = 0;
        while (written < total) {
            for (&self.slots) |*slot| {
                if (slot.active) self.drain(slot);
            }

            // Do not advance the output until the decoders have produced
            // something: writing silence here is what shifted the render.
            var waited: usize = 0;
            while (waited < 2000) : (waited += 1) {
                var starved = false;
                for (&self.slots) |*slot| {
                    if (!slot.active or slot.file == null) continue;
                    if (bufferedFrames(slot) < prefill_frames) starved = true;
                }
                if (!starved) break;
                for (&self.slots) |*slot| {
                    if (slot.active) self.drain(slot);
                }
                self.io.sleep(.{ .nanoseconds = std.time.ns_per_ms }, .awake) catch {};
            }

            try self.reapFailed();
            const frames: usize = if (total - written < tick_frames) total - written else tick_frames;
            // No clock and no scheduled starts: the render begins at the seek
            // and runs. A clock of maxInt overflowed `now + block_ns`.
            self.mixFrames(frames, 0);
            try out.writeStreamingAll(self.io, std.mem.sliceAsBytes(self.out[0 .. frames * channels]));
            written += frames;

            var empty = true;
            for (&self.slots) |*slot| {
                if (slot.active and slot.head != slot.tail) empty = false;
            }
            if (empty) self.io.sleep(.{ .nanoseconds = std.time.ns_per_ms }, .awake) catch {};
        }

        try self.reapFailed();
    }

    fn releaseAll(self: *Mixer) void {
        for (0..max_lanes) |index| self.releaseLane(index);
    }

    /// A decoder that reached its end without a clean exit produced no valid
    /// audio: the render must fail, not pad the file with silence.
    fn reapFailed(self: *Mixer) !void {
        for (&self.slots) |*slot| {
            if (!slot.active or slot.file != null) continue;
            var child = slot.child orelse continue;
            slot.child = null;
            const term = child.wait(self.io) catch return error.DecoderFailed;
            if (term != .exited or term.exited != 0) return error.DecoderFailed;
        }
    }

    fn pumpMain(self: *Mixer) void {
        while (self.running.load(.acquire)) {
            self.io.sleep(.{ .nanoseconds = 5 * std.time.ns_per_ms }, .awake) catch {};
            if (!self.running.load(.acquire)) break;

            // 100 ms of runway: at 40 ms a late wake-up emptied the queue and
            // clicked. The queue is capped so latency stays fixed.
            const target_bytes = sample_rate * channels * @sizeOf(f32) * 100 / 1000;
            const queued = self.device.queued();
            if (queued >= target_bytes) continue;
            var frames = (target_bytes - queued) / (channels * @sizeOf(f32));
            if (frames > tick_frames) frames = tick_frames;
            if (frames == 0) frames = 64;

            const now = self.nowNs();
            if (!self.mutex.tryLock()) continue;

            for (&self.slots) |*slot| {
                if (!slot.active) continue;
                self.drain(slot);
            }
            for (&self.incoming) |*slot| {
                if (!slot.active) continue;
                self.drain(slot);
            }
            self.mixFrames(frames, now);
            self.mutex.unlock(self.io);

            if (self.out.len < frames * channels) continue;
            self.device.write(self.out[0 .. frames * channels]);
            self.writeCue(frames, queued, target_bytes);
            _ = self.clock_frames.fetchAdd(frames, .monotonic);
        }
    }

    /// The cue device runs on its own clock: it starts as far behind as the
    /// master runway and drops blocks rather than let its queue grow.
    fn writeCue(self: *Mixer, frames: usize, master_queued: usize, target_bytes: usize) void {
        if (!self.cue.routed()) return;
        const cue_queued = self.cue.queued();
        // shortcut: no resampling between clocks, so a slower cue device drops blocks; add drift correction if it clicks.
        if (cue_queued > 2 * target_bytes) return;
        if (cue_queued == 0) self.cue.writeSilence(master_queued);
        self.cue.write(self.cue_out[0 .. frames * channels]);
    }
};

const testing = std.testing;

fn bandChain(params: EqParams) [band_count]Biquad {
    var bands: [band_count]Biquad = @splat(.{});
    for (&bands, 0..) |*bq, band| bq.setBand(band, params);
    return bands;
}

/// Steady-state gain of a chain at `hz`, in dB, measured on a sine.
fn sineGainDb(bands: []Biquad, hz: f32) f32 {
    const amplitude: f32 = 0.25;
    const settle = 8_000;
    const total = 24_000;
    const step = 2 * std.math.pi * hz / sample_rate;
    var phase: f32 = 0;
    var peak: f32 = 0;
    for (0..total) |i| {
        const input = amplitude * @sin(phase);
        phase += step;
        if (phase > 2 * std.math.pi) phase -= 2 * std.math.pi;
        var out = input;
        for (bands) |*bq| out = bq.process(out);
        if (i >= settle) peak = @max(peak, @abs(out));
    }
    return 20 * @log10(peak / amplitude);
}

/// The last start time this block can honour. Saturates: an offline caller may
/// pass a clock near the integer limit, and `now + block_ns` would wrap to a
/// negative horizon and skip every lane, which is how the render went silent.
fn horizon(now: i128, block_ns: i128) i128 {
    if (now > std.math.maxInt(i128) - block_ns) return std.math.maxInt(i128);
    return now + block_ns;
}

/// Frames the device has played: what the pump wrote, less what is still
/// waiting in the output queue. Read `written` before the queue: the pump may
/// write in between, and that ordering can only put the picture up to one tick
/// behind the sound, never ahead of it.
fn heardFrames(written: u64, queued_bytes: usize) u64 {
    const queued_frames = @min(queued_bytes / (channels * @sizeOf(f32)), max_runway_frames);
    return written -| queued_frames;
}

test "the heard position trails the written one by the queue" {
    // One second written, a 100 ms runway still queued.
    const queued = 48_000 * channels * @sizeOf(f32) / 10;
    try testing.expectEqual(@as(u64, 43_200), heardFrames(48_000, queued));
    // A queue longer than what was written cannot report negative progress.
    try testing.expectEqual(@as(u64, 0), heardFrames(100, queued));
}

test "the start horizon saturates instead of overflowing" {
    try testing.expectEqual(@as(i128, 10), horizon(0, 10));
    try testing.expectEqual(std.math.maxInt(i128), horizon(std.math.maxInt(i128), 10));
    try testing.expectEqual(std.math.maxInt(i128), horizon(std.math.maxInt(i128) - 5, 10));
}

test "a queue report past the runway holds the playhead, it does not freeze it" {
    // A driver claiming a second queued: only the 110 ms runway is believed.
    const absurd = 48_000 * channels * @sizeOf(f32);
    try testing.expectEqual(@as(u64, 48_000 - 5_280), heardFrames(48_000, absurd));
}

test "a low shelf lifts the bass and leaves the treble alone" {
    var params: EqParams = .{};
    params.gain_db = .{ 12, 0, 0 };
    var bands = bandChain(params);
    try testing.expect(sineGainDb(&bands, 50) > 10);
    try testing.expect(@abs(sineGainDb(&bands, 8000)) < 1.5);
}

test "a bell touches its centre only" {
    var params: EqParams = .{};
    params.gain_db = .{ 0, 12, 0 };
    var bands = bandChain(params);
    try testing.expectApproxEqAbs(@as(f32, 12), sineGainDb(&bands, 1000), 0.5);
    try testing.expect(@abs(sineGainDb(&bands, 100)) < 1);
    try testing.expect(@abs(sineGainDb(&bands, 16000)) < 1);
}

test "a high shelf cuts the top without touching the bass" {
    var params: EqParams = .{};
    params.gain_db = .{ 0, 0, -12 };
    var bands = bandChain(params);
    try testing.expect(sineGainDb(&bands, 16000) < -8);
    try testing.expect(@abs(sineGainDb(&bands, 200)) < 1);
}

test "a staged handoff mixes outgoing samples through its scheduled boundary" {
    var mixer = Mixer.init(testing.allocator, std.testing.io);
    defer mixer.deinit();

    const old_ring = mixer.slots[0].ring;
    mixer.slots[0] = .{
        .active = true,
        .uid = 7,
        .start_s = 0,
        .tempo = 1,
        .ready = true,
        .started = true,
        .head = 480,
        .ring = old_ring,
    };
    @memset(old_ring[0 .. 480 * channels], 0.25);

    const incoming_ring = mixer.incoming[0].ring;
    mixer.incoming[0] = .{
        .active = true,
        .uid = 7,
        .start_s = 1,
        .tempo = 1,
        .start_at_ns = 5_000_000,
        .head = prefill_frames,
        .ring = incoming_ring,
    };
    @memset(incoming_ring[0 .. prefill_frames * channels], 0.75);

    mixer.mixFrames(480, 0);

    for (0..240 * channels) |sample| {
        try testing.expectApproxEqAbs(@as(f32, 0.25), mixer.out[sample], 0.0001);
    }
    for (240 * channels..480 * channels) |sample| {
        try testing.expectApproxEqAbs(@as(f32, 0.75), mixer.out[sample], 0.0001);
    }
    try testing.expectEqual(@as(i128, 5_000_000), mixer.slots[0].started_ns);
}

test "removing a lane cancels its staged pass before mixing" {
    var mixer = Mixer.init(testing.allocator, std.testing.io);
    defer mixer.deinit();

    const old_ring = mixer.slots[0].ring;
    mixer.slots[0] = .{
        .active = true,
        .uid = 7,
        .ready = true,
        .started = true,
        .head = 480,
        .ring = old_ring,
    };
    @memset(old_ring[0 .. 480 * channels], 0.25);

    const incoming_ring = mixer.incoming[0].ring;
    mixer.incoming[0] = .{
        .active = true,
        .uid = 7,
        .start_at_ns = 5_000_000,
        .head = prefill_frames,
        .ring = incoming_ring,
    };
    @memset(incoming_ring[0 .. prefill_frames * channels], 0.75);

    mixer.applyBatch(&.{});
    mixer.mixFrames(480, 0);

    try testing.expect(!mixer.slots[0].active);
    try testing.expect(!mixer.incoming[0].active);
    try testing.expectEqual(LaneState.missing, mixer.laneState(7));
    for (mixer.out[0 .. 480 * channels]) |sample| try testing.expectEqual(@as(f32, 0), sample);
}
test "changing a lane's track cancels its obsolete staged pass" {
    var mixer = Mixer.init(testing.allocator, std.testing.io);
    defer mixer.deinit();

    const old_ring = mixer.slots[0].ring;
    mixer.slots[0] = .{
        .active = true,
        .uid = 7,
        .track_id = 7,
        .ready = true,
        .started = true,
        .head = 480,
        .ring = old_ring,
    };
    @memset(old_ring[0 .. 480 * channels], 0.25);

    const incoming_ring = mixer.incoming[0].ring;
    mixer.incoming[0] = .{
        .active = true,
        .uid = 7,
        .track_id = 7,
        .head = prefill_frames,
        .ring = incoming_ring,
    };
    @memset(incoming_ring[0 .. prefill_frames * channels], 0.75);

    const replacement = Lane{
        .uid = 7,
        .track = Track.init(8, "Replacement", "Artist"),
        .start_s = 0,
        .tempo = 1,
        .keylock = true,
    };
    mixer.applyBatch(&.{replacement});
    mixer.mixFrames(480, 0);

    try testing.expect(!mixer.slots[0].active);
    try testing.expect(!mixer.incoming[0].active);
    try testing.expectEqual(LaneState.missing, mixer.laneState(7));
    for (mixer.out[0 .. 480 * channels]) |sample| try testing.expectEqual(@as(f32, 0), sample);
}

test "a staged group waits for every decoder at the scheduled boundary" {
    var mixer = Mixer.init(testing.allocator, std.testing.io);
    defer mixer.deinit();

    for (0..2) |index| {
        const old_ring = mixer.slots[index].ring;
        mixer.slots[index] = .{
            .active = true,
            .uid = @intCast(index + 1),
            .start_s = 0,
            .tempo = 1,
            .ready = true,
            .started = true,
            .head = 480,
            .ring = old_ring,
        };
        @memset(old_ring[0 .. 480 * channels], 0.125);

        const incoming_ring = mixer.incoming[index].ring;
        const buffered: usize = if (index == 0) prefill_frames else prefill_frames - 1;
        mixer.incoming[index] = .{
            .active = true,
            .uid = @intCast(index + 1),
            .start_s = 1,
            .tempo = 1.25,
            .start_at_ns = 5_000_000,
            .head = buffered,
            .file = .{ .handle = 0, .flags = .{ .nonblocking = true } },
            .ring = incoming_ring,
        };
        @memset(incoming_ring[0 .. buffered * channels], 0.25);
    }

    mixer.mixFrames(480, 0);

    for (0..2) |index| {
        try testing.expect(mixer.slots[index].active);
        try testing.expect(mixer.incoming[index].active);
    }
    try testing.expectEqual(LaneState.pending, mixer.laneState(1));
    try testing.expectEqual(LaneState.pending, mixer.laneState(2));
    for (mixer.out[0 .. 480 * channels]) |sample| {
        try testing.expectApproxEqAbs(@as(f32, 0.25), sample, 0.0001);
    }
}

test "a failed staged decoder retires its lane at the boundary its peer switches" {
    var mixer = Mixer.init(testing.allocator, std.testing.io);
    defer mixer.deinit();
    const failed_ring = mixer.slots[0].ring;
    mixer.slots[0] = .{
        .active = true,
        .uid = 1,
        .ready = true,
        .started = true,
        .head = 480,
        .ring = failed_ring,
    };
    @memset(failed_ring[0 .. 480 * channels], 0.5);
    mixer.incoming[0].active = true;
    mixer.incoming[0].uid = 1;
    mixer.incoming[0].start_at_ns = 5_000_000;

    const old_ring = mixer.slots[1].ring;
    mixer.slots[1] = .{
        .active = true,
        .uid = 2,
        .ready = true,
        .started = true,
        .head = 480,
        .ring = old_ring,
    };
    @memset(old_ring[0 .. 480 * channels], 0.125);
    const incoming_ring = mixer.incoming[1].ring;
    mixer.incoming[1] = .{
        .active = true,
        .uid = 2,
        .tempo = 1.25,
        .start_at_ns = 5_000_000,
        .head = prefill_frames,
        .ring = incoming_ring,
    };
    @memset(incoming_ring[0 .. prefill_frames * channels], 0.25);

    try testing.expectEqual(LaneState.pending, mixer.laneState(1));
    mixer.mixFrames(480, 0);

    try testing.expectEqual(@as(i128, 5_000_000), mixer.slots[1].started_ns);
    try testing.expectEqual(LaneState.ended, mixer.laneState(1));
    for (0..240 * channels) |sample| {
        try testing.expectApproxEqAbs(@as(f32, 0.625), mixer.out[sample], 0.0001);
    }
    for (240 * channels..480 * channels) |sample| {
        try testing.expectApproxEqAbs(@as(f32, 0.25), mixer.out[sample], 0.0001);
    }
}

test "a bar start the clock has passed is refused, an immediate start is not" {
    var mixer = Mixer.init(testing.allocator, std.testing.io);
    defer mixer.deinit();
    for (0..2) |index| {
        const ring = mixer.slots[index].ring;
        mixer.slots[index] = .{
            .active = true,
            .uid = @intCast(index + 1),
            .ready = true,
            .head = prefill_frames,
            .start_at_ns = if (index == 0) 5_000_000 else 0,
            .rejoin = index == 0,
            .ring = ring,
        };
        @memset(ring[0 .. prefill_frames * channels], 0.25);
    }

    mixer.mixFrames(480, 10_000_000);

    try testing.expect(!mixer.slots[0].started);
    try testing.expect(mixer.slots[1].started);
}

test "an unchanged staged decoder is reused when its start is rescheduled" {
    var mixer = Mixer.init(testing.allocator, std.testing.io);
    defer mixer.deinit();

    const old_ring = mixer.slots[0].ring;
    mixer.slots[0] = .{
        .active = true,
        .uid = 7,
        .track_id = 3,
        .start_s = 0,
        .tempo = 1,
        .keylock = true,
        .ring = old_ring,
    };
    const incoming_ring = mixer.incoming[0].ring;
    mixer.incoming[0] = .{
        .active = true,
        .uid = 7,
        .track_id = 3,
        .start_s = 10,
        .tempo = 1.5,
        .keylock = true,
        .start_at_ns = 5_000_000,
        .head = 2,
        .ring = incoming_ring,
    };
    incoming_ring[0] = 0.5;

    var eq: EqParams = .{};
    eq.gain_db = .{ 6, 0, 0 };
    const lane = Lane{
        .uid = 7,
        .track = Track.init(3, "Track", "Artist"),
        .start_s = 10,
        .tempo = 1.5,
        .eq = eq,
        .muted = true,
        .trim_db = -3,
        .keylock = true,
        .start_at_ns = 15_000_000,
    };

    try testing.expectEqual(Mixer.Applied.staged, mixer.applyAt(0, lane));

    try testing.expect(mixer.slots[0].active);
    try testing.expect(mixer.incoming[0].active);
    try testing.expectEqual(@as(usize, 2), mixer.incoming[0].head);
    try testing.expectEqual(@as(f32, 0.5), mixer.incoming[0].ring[0]);
    try testing.expectEqual(@as(i128, 15_000_000), mixer.incoming[0].start_at_ns);
    try testing.expectEqual(@as(f32, 6), mixer.slots[0].eq.gain_db[0]);
    try testing.expectEqual(@as(f32, 6), mixer.incoming[0].eq.gain_db[0]);
    try testing.expect(mixer.slots[0].muted);
    try testing.expect(mixer.incoming[0].muted);
    try testing.expectEqual(@as(f32, -3), mixer.slots[0].trim_db);
    try testing.expectEqual(@as(f32, -3), mixer.incoming[0].trim_db);
}
test "a missed staged start keeps sounding until the decoder is rescheduled" {
    var mixer = Mixer.init(testing.allocator, std.testing.io);
    defer mixer.deinit();

    const old_ring = mixer.slots[0].ring;
    mixer.slots[0] = .{
        .active = true,
        .uid = 7,
        .track_id = 3,
        .start_s = 0,
        .tempo = 1,
        .keylock = true,
        .ready = true,
        .started = true,
        .head = 480,
        .ring = old_ring,
    };
    @memset(old_ring[0 .. 480 * channels], 0.25);

    const incoming_ring = mixer.incoming[0].ring;
    mixer.incoming[0] = .{
        .active = true,
        .uid = 7,
        .track_id = 3,
        .start_s = 1,
        .tempo = 1.25,
        .keylock = true,
        .start_at_ns = 5_000_000,
        .head = prefill_frames,
        .ring = incoming_ring,
    };
    @memset(incoming_ring[0 .. prefill_frames * channels], 0.75);

    mixer.mixFrames(480, 10_000_000);

    try testing.expect(mixer.slots[0].active);
    try testing.expect(mixer.incoming[0].active);
    try testing.expectEqual(LaneState.pending, mixer.laneState(7));
    for (mixer.out[0 .. 480 * channels]) |sample| {
        try testing.expectApproxEqAbs(@as(f32, 0.25), sample, 0.0001);
    }

    const lane = Lane{
        .uid = 7,
        .track = Track.init(3, "Track", "Artist"),
        .start_s = 1,
        .tempo = 1.25,
        .keylock = true,
        .start_at_ns = 20_000_000,
    };
    try testing.expectEqual(Mixer.Applied.staged, mixer.applyAt(0, lane));
    try testing.expectEqual(@as(usize, prefill_frames), mixer.incoming[0].head);
    try testing.expectEqual(@as(i128, 20_000_000), mixer.incoming[0].start_at_ns);

    mixer.mixFrames(480, 20_000_000);

    try testing.expect(!mixer.incoming[0].active);
    try testing.expectEqual(@as(i128, 20_000_000), mixer.slots[0].started_ns);
    for (mixer.out[0 .. 480 * channels]) |sample| {
        try testing.expectApproxEqAbs(@as(f32, 0.75), sample, 0.0001);
    }
}

test "stop cancels active and staged decoders without leaving audible samples" {
    var mixer = Mixer.init(testing.allocator, std.testing.io);
    defer mixer.deinit();

    for (0..5) |index| {
        const uid: u64 = @intCast(index + 1);
        const slot_ring = mixer.slots[index].ring;
        mixer.slots[index] = .{
            .active = true,
            .uid = uid,
            .head = 1,
            .ring = slot_ring,
        };
        slot_ring[0] = 0.25;

        const incoming_ring = mixer.incoming[index].ring;
        mixer.incoming[index] = .{
            .active = true,
            .uid = uid,
            .head = 1,
            .ring = incoming_ring,
        };
        incoming_ring[0] = 0.5;
    }

    mixer.stop();
    mixer.mixFrames(1, 0);

    for (&mixer.slots) |*slot| try testing.expect(!slot.active);
    for (&mixer.incoming) |*slot| try testing.expect(!slot.active);
    for (mixer.out[0..channels]) |sample| try testing.expectEqual(@as(f32, 0), sample);
}

test "a cued lane reaches the cue bus while its mute keeps it off the master" {
    var mixer = Mixer.init(testing.allocator, std.testing.io);
    defer mixer.deinit();

    const cued_ring = mixer.slots[0].ring;
    mixer.slots[0] = .{ .active = true, .uid = 1, .head = 1, .ring = cued_ring, .muted = true, .cued = true };
    cued_ring[0] = 0.25;
    const master_ring = mixer.slots[1].ring;
    mixer.slots[1] = .{ .active = true, .uid = 2, .head = 1, .ring = master_ring };
    master_ring[0] = 0.5;

    mixer.mixFrames(1, 0);

    try testing.expectEqual(@as(f32, 0.5), mixer.out[0]);
    try testing.expectEqual(@as(f32, 0.25), mixer.cue_out[0]);
}

test "all bands at unity are flat" {
    const flat: EqParams = .{};
    try testing.expect(flat.isFlat());
    var params: EqParams = .{};
    params.gain_db = .{ 0, 0.5, 0 };
    try testing.expect(!params.isFlat());
}

test "responseDb agrees with the rendered shelf" {
    var params: EqParams = .{};
    params.gain_db = .{ 12, 0, 0 };
    try testing.expectApproxEqAbs(@as(f32, 11.54), responseDb(params, 50), 0.1);
}

test "presets shape the expected side of the spectrum" {
    const lpf = presetEq(.lpf);
    try testing.expect(responseDb(lpf, 4000) < -6);
    try testing.expect(@abs(responseDb(lpf, 100)) < 1);

    const hpf = presetEq(.hpf);
    try testing.expect(responseDb(hpf, 100) < -6);
    try testing.expect(@abs(responseDb(hpf, 8000)) < 1);

    const bpf = presetEq(.bpf);
    try testing.expect(responseDb(bpf, 1000) > 6);
    try testing.expect(responseDb(bpf, 100) < -6);
}

test "the spectrum peaks in the band that contains the tone" {
    var slot: Slot = .{};
    const tone_hz: f32 = 1000;
    for (0..fft_size) |i| {
        slot.fft_window[i] = 0.5 * @sin(2 * std.math.pi * tone_hz * @as(f32, @floatFromInt(i)) / sample_rate);
    }
    computeSpectrum(&slot);

    var best: usize = 0;
    for (slot.spectrum, 0..) |value, band| {
        if (value > slot.spectrum[best]) best = band;
    }
    try testing.expect(spectrumFreq(best) <= tone_hz);
    try testing.expect(tone_hz < spectrumFreq(best + 1));
}

test "a scheduled start lands on its exact frame" {
    try testing.expectEqual(@as(usize, 0), Mixer.startOffset(0, 0, 480));
    try testing.expectEqual(@as(usize, 240), Mixer.startOffset(0, 5_000_000, 480));
    try testing.expectEqual(@as(usize, 479), Mixer.startOffset(0, 9_999_999, 480));
    try testing.expectEqual(@as(usize, 480), Mixer.startOffset(0, 10_000_000, 480));
    try testing.expectEqual(@as(usize, 0), Mixer.startOffset(7_000, 3_000, 480));
}

test "a new lane waits when its retune group misses the shared boundary" {
    var mixer = Mixer.init(testing.allocator, std.testing.io);
    defer mixer.deinit();
    defer mixer.incoming[0].file = null;
    seedRetuneWithJoin(&mixer);

    mixer.mixFrames(480, 0);
    try testing.expect(!mixer.slots[1].started);
    mixer.mixFrames(480, 10_000_000);
    try testing.expect(!mixer.slots[1].started);
    try testing.expectEqual(LaneState.pending, mixer.laneState(2));
}

test "a render whose decoder fails is an error, not silence" {
    var mixer = Mixer.init(testing.allocator, std.testing.io);
    defer mixer.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const out = try tmp.dir.createFile(std.testing.io, "mix.raw", .{});
    defer out.close(std.testing.io);
    var track = Track.init(1, "missing", "artist");
    track.file_path = "/nonexistent/alchimix-render-input.mp3";
    const lanes = [_]Lane{.{ .track = track, .tempo = 1, .start_s = 0, .keylock = true }};
    try testing.expectError(error.DecoderFailed, mixer.render(&lanes, 0.1, out));
}

test "an unstarted join keeps its buffer when the shared boundary is rescheduled" {
    var mixer = Mixer.init(testing.allocator, std.testing.io);
    defer mixer.deinit();
    defer {
        mixer.incoming[0].file = null;
        mixer.slots[0].file = null;
    }
    seedRetuneWithJoin(&mixer);
    mixer.incoming[0].head = prefill_frames;
    mixer.incoming[0].start_at_ns = 15_000_000;
    const ring = mixer.slots[1].ring.ptr;
    _ = mixer.applyAt(1, .{
        .uid = 2,
        .track = Track.init(2, "joining", "artist"),
        .tempo = 1.25,
        .start_s = 0,
        .keylock = true,
        .start_at_ns = 15_000_000,
    });
    try testing.expectEqual(@as(i128, 15_000_000), mixer.slots[1].start_at_ns);
    try testing.expectEqual(ring, mixer.slots[1].ring.ptr);

    mixer.mixFrames(480, 10_000_000);
    try testing.expectEqual(@as(i128, 15_000_000), mixer.slots[0].started_ns);
    try testing.expectEqual(mixer.slots[0].started_ns, mixer.slots[1].started_ns);
    for (mixer.out[240 * channels .. 480 * channels]) |sample| {
        try testing.expectApproxEqAbs(@as(f32, 0.375), sample, 0.0001);
    }
}

fn seedRetuneWithJoin(mixer: *Mixer) void {
    mixer.slots[0].active = true;
    mixer.slots[0].uid = 1;
    mixer.slots[0].started = true;
    mixer.slots[0].ready = true;
    mixer.slots[0].head = 480;
    @memset(mixer.slots[0].ring[0 .. 480 * channels], 0.125);
    const incoming_ring = mixer.incoming[0].ring;
    mixer.incoming[0] = .{
        .active = true,
        .uid = 1,
        .tempo = 1.25,
        .start_at_ns = 5_000_000,
        .head = prefill_frames - 1,
        .file = .{ .handle = 0, .flags = .{ .nonblocking = true } },
        .ring = incoming_ring,
    };
    @memset(incoming_ring[0 .. prefill_frames * channels], 0.25);
    const joining_ring = mixer.slots[1].ring;
    mixer.slots[1] = .{
        .active = true,
        .uid = 2,
        .track_id = 2,
        .start_s = 0,
        .tempo = 1.25,
        .start_at_ns = 5_000_000,
        .head = prefill_frames,
        .ring = joining_ring,
    };
    @memset(joining_ring[0 .. prefill_frames * channels], 0.125);
}
