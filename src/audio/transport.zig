//! Playback transport: which lanes play, where each one sits, and the mixer
//! batch that makes it audible.
//!
//! The transport never guesses how long a decoder takes to start. It asks the
//! mixer when a lane actually began producing samples, and derives the master
//! beat from that audio clock. A lane that is still buffering sits at its
//! start beat, so a cold start or a late join cannot run ahead of the sound.

const std = @import("std");
const analysis_mod = @import("../domain/analysis.zig");
const track_mod = @import("../domain/track.zig");
const mixer = @import("mixer.zig");

pub const max_lanes = mixer.max_lanes;

/// Everything the transport needs about one grid lane that the app owns.
pub const LaneInfo = struct {
    track: track_mod.Track,
    analysis: ?*const analysis_mod.Analysis = null,
    /// Tempo of the track's own grid, or the track's tagged tempo.
    grid_bpm: f32 = 128,
    /// Length of the analysed grid, in beats.
    total_beats: f32 = 0,
    /// Beats to subtract from a local beat to land on a downbeat.
    offset: f32 = 0,
    /// Beat index of the first downbeat.
    first_downbeat: f32 = 0,
};

pub const Clock = struct {
    context: *anyopaque,
    nowNs: *const fn (*anyopaque) i128,
    /// What is leaving the output now, when that trails `nowNs` by an output
    /// queue. Null runs the picture on `nowNs`.
    audibleNs: ?*const fn (*anyopaque) i128 = null,
};

pub const Output = struct {
    context: *anyopaque,
    play: *const fn (*anyopaque, lanes: []const mixer.Lane) void,
    stop: *const fn (*anyopaque) void,
    laneState: *const fn (*anyopaque, uid: u64) mixer.LaneState,
    spectrum: *const fn (*anyopaque, uid: u64, out: []f32) void,
    level: *const fn (*anyopaque, uid: u64) f32,
};

/// Whether a fresh lane waits for the next master bar or starts at once.
pub const Join = enum { bar, now, next_bar };

const Slot = struct {
    /// Unique identity for the mixer: a crate may hold the same track twice.
    uid: u64 = 0,
    track_id: u64 = 0,
    index: usize = 0,
    track: track_mod.Track = .{ .id = 0, .title = "", .artist = "" },
    analysis: ?*const analysis_mod.Analysis = null,
    grid_bpm: f32 = 128,
    total_beats: f32 = 0,
    offset: f32 = 0,
    first_downbeat: f32 = 0,
    /// Pose the lane plays from, or its resting beat when stopped.
    beat: f32 = 0,
    /// Unrounded pose, so sub-beat drags are not lost to snapping.
    beat_raw: f32 = 0,
    playing: bool = false,
    /// Stopped by the global pause on the exact beat it had reached, so a
    /// resume drops it back in there.
    held: bool = false,
    /// Waiting for the first lane's audio to start the clock: with no bar to
    /// join, starting now would land this lane off the other lanes' grid.
    awaiting_clock: bool = false,
    /// True once the mixer's reported start time is known; audio time zero is
    /// a valid start, so this cannot be a sentinel.
    start_latched: bool = false,
    /// Master beat when the lane's audio actually began.
    started_master: f32 = 0,
    /// The mixer's own report of when the current stream began, so a staged
    /// pass taking over is visible as a new instant.
    started_at_ns: ?i128 = null,
    /// The pass waiting to take over: a seek keeps its target, a retune
    /// recomputes its target whenever its bar moves.
    pending: ?Handoff = null,
    previous_pass: ?struct {
        beat: f32,
        started_master: f32,
        until_ns: i128,
    } = null,
    /// Audio-clock time the lane may become audible; zero means as soon as the
    /// decoder is ready. Absolute so a repeated mix cannot push it later.
    start_at_ns: i128 = 0,
    eq: mixer.EqParams = .{},
    eq_preset: mixer.EqPreset = .none,
    /// Plays on silently: the lane keeps its clock and position.
    muted: bool = false,
    /// Sent to the cue output. At most one lane is cued.
    cued: bool = false,
    /// Post-EQ lane gain, in dB.
    trim_db: f32 = 0,
    /// True when this start rejoins other lanes mid-song, so a missed bar must
    /// be retried rather than joined late.
    rejoin: bool = false,
    /// Set for a retune, so the mixer restarts this decoder even when the
    /// folded position and tempo round to the same values.
    restart: bool = false,
    /// A bar range the lane wraps inside. Equal values mean no loop.
    loop_begin: f32 = 0,
    loop_end: f32 = 0,
    /// The wrap for this pass is already scheduled, waiting on its instant.
    loop_armed: bool = false,
    /// A group retune lands at this instant; until then the loop keeps
    /// wrapping at the clock tempo, so the outgoing pass never runs past it.
    retune_at: i128 = 0,
    /// Set while the grid sync walks the crate.
    seen: bool = false,
};

const Handoff = union(enum) {
    seek: f32,
    retune: f32,

    fn beat(self: Handoff) f32 {
        return switch (self) {
            inline else => |target| target,
        };
    }
};

/// How late a lane may start before it is moved to the next bar.
const start_grace_ns: i128 = 100_000_000;

/// How far ahead of the loop point the wrap is handed to the mixer. A restart
/// needs its decoder filled before the swap, or the seam is a hole.
const loop_preroll_s: f32 = 0.25;

pub const Transport = struct {
    allocator: std.mem.Allocator,
    output: Output,
    clock: Clock,
    /// One entry per crate lane, in call order after a sync. Only lanes that
    /// are playing are handed to the mixer, capped at its lane count.
    slots: std.ArrayListUnmanaged(Slot) = .empty,
    next_uid: u64 = 1,
    /// Master beat at `clock_base_ns`, advanced at `bpm`.
    running: bool = false,
    clock_base_ns: i128 = 0,
    clock_base_beat: f32 = 0,
    bpm: f32 = 128,
    clock_bpm: f32 = 128,
    previous_bpm: f32 = 128,
    keylock: bool = true,
    /// Lane held by the pointer: paused for the jog, resumed on release.
    jog: ?usize = null,
    /// How the release rejoins: the waveform resumes at once, the navigator
    /// waits for the next master bar so the lane stays on the grid.
    jog_join: Join = .now,
    /// True between a global pause and its resume.
    paused: bool = false,
    /// True while the mixer holds a batch, so an identical one is not resent.
    mixed: bool = false,
    mix_key: u64 = 0,

    pub fn init(allocator: std.mem.Allocator, output: Output, clock: Clock) Transport {
        return .{ .allocator = allocator, .output = output, .clock = clock };
    }

    pub fn deinit(self: *Transport) void {
        self.slots.deinit(self.allocator);
        self.* = undefined;
    }

    /// Starts a grid sync. Every known lane is marked unseen; `endSync`
    /// releases the ones that the app did not resolve again.
    pub fn beginSync(self: *Transport) void {
        for (self.slots.items) |*slot| slot.seen = false;
    }

    /// Shifts lane positions for a crate insert at `index`. Playback state
    /// follows the track it belongs to.
    pub fn insert(self: *Transport, index: usize) void {
        for (self.slots.items) |*slot| {
            if (slot.index >= index) slot.index += 1;
        }
        if (self.jog) |jog| {
            if (jog >= index) self.jog = jog + 1;
        }
    }

    /// Deletes the lane at `index` and shifts the positions after it.
    pub fn remove(self: *Transport, index: usize) void {
        var dropped = false;
        var i: usize = 0;
        while (i < self.slots.items.len) {
            const slot = &self.slots.items[i];
            if (slot.index == index) {
                if (slot.playing) dropped = true;
                _ = self.slots.swapRemove(i);
                continue;
            }
            if (slot.index > index) slot.index -= 1;
            i += 1;
        }
        if (self.jog) |jog| {
            if (jog == index) {
                self.jog = null;
            } else if (jog > index) {
                self.jog = jog - 1;
            }
        }
        if (dropped) {
            self.pushMix();
            if (!self.anyPlaying()) self.stopClock();
        }
    }

    /// Remaps lane positions for a crate move to a gap index, matching
    /// `Crate.moveTo`.
    pub fn move(self: *Transport, from: usize, gap: usize) void {
        const target = if (from < gap) gap - 1 else gap;
        if (target == from) return;
        for (self.slots.items) |*slot| {
            if (slot.index == from) {
                slot.index = target;
            } else if (from < target and slot.index > from and slot.index <= target) {
                slot.index -= 1;
            } else if (target < from and slot.index >= target and slot.index < from) {
                slot.index += 1;
            }
        }
        if (self.jog) |jog| {
            if (jog == from) {
                self.jog = target;
            } else if (from < jog and jog <= target) {
                self.jog = jog - 1;
            } else if (target <= jog and jog < from) {
                self.jog = jog + 1;
            }
        }
    }

    pub fn resolve(self: *Transport, index: usize, info: LaneInfo) void {
        const slot = self.slotFor(index, info) orelse return;
        self.fill(slot, index, info);
    }

    /// Releases lanes no longer in the grid. Must run before the app frees
    /// their analysis, which the slots point at.
    pub fn endSync(self: *Transport) void {
        var dropped = false;
        var i = self.slots.items.len;
        while (i > 0) {
            i -= 1;
            if (self.slots.items[i].seen) continue;
            if (self.slots.items[i].playing) dropped = true;
            _ = self.slots.swapRemove(i);
        }
        if (dropped) {
            self.pushMix();
            if (!self.anyPlaying()) self.stopClock();
        }
    }

    /// Advances the playing lanes from the audio clock, starts lanes the mixer
    /// has begun, and stops lanes that reached their end or lost their decoder.
    pub fn sync(self: *Transport) void {
        const now = self.nowNs();
        var changed = false;
        for (self.slots.items) |*slot| {
            if (!slot.playing) continue;
            if (slot.awaiting_clock) {
                // The clock now exists, so join the first bar after it. A lane
                // that was waiting behind the only other one starts as the
                // anchor instead, or it would wait forever.
                if (self.running) {
                    slot.awaiting_clock = false;
                    slot.start_at_ns = self.nextBarAt(now);
                    slot.rejoin = true;
                    changed = true;
                } else if (!self.otherPlaying(slot)) {
                    slot.awaiting_clock = false;
                    slot.start_at_ns = 0;
                    changed = true;
                }
                continue;
            }
            switch (self.output.laneState(self.output.context, slot.uid)) {
                .missing, .ended => {
                    self.finishAt(slot, now);
                    changed = true;
                    continue;
                },
                .busy => {},
                .pending => {
                    // A rejoin can miss its bar while the decoder prefills.
                    // Put it back on the next bar instead of joining mid-bar.
                    // A joint start keeps its bar: its lanes start together,
                    // so they stay in sync with each other.
                    if (slot.rejoin and (!slot.start_latched or slot.pending != null) and slot.start_at_ns != 0 and now > slot.start_at_ns + start_grace_ns) {
                        slot.start_at_ns = self.nextBarAt(now);
                        if (slot.pending) |handoff| {
                            if (handoff == .retune) slot.pending = .{ .retune = self.retunePose(slot, slot.start_at_ns) };
                        }
                        changed = true;
                    }
                },
                .started => |started| {
                    self.latchStart(slot, started);
                },
            }
            if (slot.pending != null) continue;
            if (slot.retune_at != 0 and self.deferredRetuneDue(slot, now)) {
                self.installRetune(slot);
                changed = true;
                continue;
            }
            if (slot.start_latched and slot.loop_end > slot.loop_begin) {
                if (self.wrapLoop(slot, now)) changed = true;
                continue;
            }
            if (slot.start_latched and slot.total_beats > 0) {
                if (self.beatAt(slot, now) >= slot.total_beats) {
                    self.finishAt(slot, now);
                    changed = true;
                }
            }
        }
        if (changed) self.pushMix();
        if (!self.anyPlaying()) self.stopClock();
    }

    pub fn start(self: *Transport, index: usize, join: Join) void {
        const slot = self.slotAt(index) orelse return;
        self.beginStart(slot, join, false);
    }

    /// Starts every playable lane in one mixer batch, so the joint gate makes
    /// them begin on the same audio sample.
    pub fn startAll(self: *Transport) void {
        const now = self.nowNs();
        const start_at = self.joinAt(self.barStartAt(now));
        var any = false;
        while (self.playingCount() < max_lanes) {
            var best: ?*Slot = null;
            for (self.slots.items) |*slot| {
                if (slot.playing or slot.analysis == null) continue;
                if (best == null or slot.index < best.?.index) best = slot;
            }
            const slot = best orelse break;
            self.poseForStart(slot);
            slot.playing = true;
            slot.start_latched = false;
            slot.rejoin = self.running and self.clock_bpm != self.bpm;
            slot.start_at_ns = start_at;
            any = true;
        }
        if (any) self.pushMix();
    }

    /// Starts just these lanes in one batch, on the same bar. Returns whether
    /// any lane could start.
    pub fn startGroup(self: *Transport, indices: []const usize) bool {
        const now = self.nowNs();
        const start_at = self.joinAt(self.barStartAt(now));
        var any = false;
        for (indices) |index| {
            if (self.playingCount() >= max_lanes) break;
            const slot = self.slotAt(index) orelse continue;
            if (slot.playing or slot.analysis == null) continue;
            self.poseForStart(slot);
            slot.playing = true;
            slot.start_latched = false;
            slot.rejoin = self.running and self.clock_bpm != self.bpm;
            slot.start_at_ns = start_at;
            any = true;
        }
        if (any) self.pushMix();
        return any;
    }

    /// Stops just these lanes, leaving the rest untouched.
    pub fn stopGroup(self: *Transport, indices: []const usize) void {
        var any = false;
        const now = self.nowNs();
        for (indices) |index| {
            const slot = self.slotAt(index) orelse continue;
            if (!slot.playing) continue;
            self.finishAt(slot, now);
            any = true;
        }
        if (!any) return;
        self.pushMix();
        if (!self.anyPlaying()) self.stopClock();
    }

    pub fn stop(self: *Transport, index: usize) void {
        const slot = self.slotAt(index) orelse return;
        if (self.jog == index) self.jog = null;
        slot.held = false;
        if (!slot.playing) return;
        self.finishAt(slot, self.nowNs());
        self.pushMix();
        if (!self.anyPlaying()) self.stopClock();
    }

    pub fn stopAll(self: *Transport) void {
        const now = self.nowNs();
        self.jog = null;
        self.paused = false;
        for (self.slots.items) |*slot| {
            slot.held = false;
            if (slot.playing) self.finishAt(slot, now);
        }
        self.pushMix();
        self.stopClock();
    }

    /// Stops every playing lane on the exact beat it reached, without snapping
    /// to a bar, and freezes the master clock with them.
    pub fn pauseAll(self: *Transport) void {
        if (self.paused) return;
        self.paused = true;
        const now = self.nowNs();
        for (self.slots.items) |*slot| {
            if (!slot.playing) continue;
            self.foldAt(slot, now);
            slot.playing = false;
            slot.held = true;
            slot.awaiting_clock = false;
        }
        self.pushMix();
        self.stopClock();
    }

    /// Restarts the lanes the pause stopped, each on the beat it held.
    pub fn resumeAll(self: *Transport) void {
        if (!self.paused) return;
        self.paused = false;
        var any = false;
        for (self.slots.items) |*slot| {
            if (!slot.held) continue;
            slot.held = false;
            if (slot.analysis == null) continue;
            slot.playing = true;
            slot.start_latched = false;
            slot.rejoin = false;
            slot.start_at_ns = 0;
            any = true;
        }
        if (any) self.pushMix();
    }

    pub fn seek(self: *Transport, index: usize, target: f32) void {
        const slot = self.slotAt(index) orelse return;
        const old_beat = slot.beat;
        const old_raw = slot.beat_raw;
        slot.beat_raw = target;
        self.snapToBar(slot);
        if (!slot.playing) {
            slot.held = false;
            return;
        }
        // A pending retune bar is a different float sum of the same instant;
        // the mixer groups only identical start times.
        const start_at = self.joinAt(self.nextBarAt(self.nowNs()));
        self.poseForStart(slot);
        slot.pending = .{ .seek = slot.beat };
        slot.retune_at = 0;
        slot.beat = old_beat;
        slot.beat_raw = old_raw;
        slot.start_at_ns = start_at;
        slot.rejoin = true;
        slot.restart = true;
        slot.loop_armed = false;
        self.pushMix();
    }

    /// Waveform drag: move by beats and land on the nearest beat. A start
    /// snaps back to a bar, so a scrub never leaves a lane between bars.
    pub fn dragBeats(self: *Transport, index: usize, delta: f32) void {
        const slot = self.slotAt(index) orelse return;
        if (slot.playing) return;
        slot.beat_raw = std.math.clamp(slot.beat_raw + delta, 0, slot.total_beats);
        snapToBeat(slot);
    }

    /// Navigator drag: move by beats and land on the nearest bar.
    pub fn dragBar(self: *Transport, index: usize, delta: f32) void {
        const slot = self.slotAt(index) orelse return;
        if (slot.playing) return;
        slot.beat_raw = std.math.clamp(slot.beat_raw + delta, 0, slot.total_beats);
        self.snapToBar(slot);
    }

    pub fn jogPause(self: *Transport, index: usize, join: Join) void {
        const slot = self.slotAt(index) orelse return;
        if (!slot.playing) return;
        self.foldAt(slot, self.nowNs());
        snapToBeat(slot);
        slot.playing = false;
        slot.start_latched = false;
        self.jog = index;
        self.jog_join = join;
        self.pushMix();
        if (!self.anyPlaying()) self.stopClock();
    }

    /// Ends the jog and resumes the lane from the nearest beat.
    pub fn jogResume(self: *Transport) void {
        const index = self.jog orelse return;
        self.jog = null;
        const slot = self.slotAt(index) orelse return;
        snapToBeat(slot);
        const join: Join = if (self.jog_join == .bar) .next_bar else self.jog_join;
        self.beginStart(slot, join, true);
    }

    /// Applies a whole EQ without restarting the decoder.
    pub fn setEq(self: *Transport, index: usize, params: mixer.EqParams) void {
        const slot = self.slotAt(index) orelse return;
        slot.eq = params;
        slot.eq_preset = .none;
        for (&slot.eq.gain_db) |*gain| gain.* = std.math.clamp(gain.*, -mixer.eq_max_gain_db, mixer.eq_max_gain_db);
        if (slot.playing) self.pushMix();
    }

    pub fn setEqGain(self: *Transport, index: usize, band: usize, gain_db: f32) void {
        const slot = self.slotAt(index) orelse return;
        if (band >= mixer.band_count) return;
        slot.eq.gain_db[band] = std.math.clamp(gain_db, -mixer.eq_max_gain_db, mixer.eq_max_gain_db);
        slot.eq_preset = .none;
        if (slot.playing) self.pushMix();
    }

    /// Moves one node: frequency and gain together, as the ball drags.
    pub fn setEqNode(self: *Transport, index: usize, band: usize, gain_db: f32, freq_hz: f32) void {
        const slot = self.slotAt(index) orelse return;
        if (band >= mixer.band_count) return;
        slot.eq.gain_db[band] = std.math.clamp(gain_db, -mixer.eq_max_gain_db, mixer.eq_max_gain_db);
        slot.eq.freq_hz[band] = std.math.clamp(freq_hz, mixer.eq_min_hz, mixer.eq_max_hz);
        slot.eq_preset = .none;
        if (slot.playing) self.pushMix();
    }

    pub fn setEqPreset(self: *Transport, index: usize, preset: mixer.EqPreset) void {
        const slot = self.slotAt(index) orelse return;
        slot.eq = mixer.presetEq(preset);
        slot.eq_preset = preset;
        if (slot.playing) self.pushMix();
    }

    pub fn eqParams(self: *Transport, index: usize) mixer.EqParams {
        const slot = self.slotAt(index) orelse return .{};
        return slot.eq;
    }

    pub fn eqPreset(self: *Transport, index: usize) mixer.EqPreset {
        const slot = self.slotAt(index) orelse return .none;
        return slot.eq_preset;
    }

    /// Silences a lane without stopping it: the decoder, position and clock
    /// all carry on.
    pub fn setMute(self: *Transport, index: usize, on: bool) void {
        const slot = self.slotAt(index) orelse return;
        if (slot.muted == on) return;
        slot.muted = on;
        if (slot.playing) self.pushMix();
    }

    pub fn muted(self: *Transport, index: usize) bool {
        const slot = self.slotAt(index) orelse return false;
        return slot.muted;
    }

    /// Cues one lane, uncueing any other. A cued lane is off the master on
    /// its own; uncueing brings it back unless it was muted independently.
    pub fn setCue(self: *Transport, index: usize, on: bool) void {
        const target = self.slotAt(index) orelse return;
        if (on) {
            for (self.slots.items) |*slot| slot.cued = false;
        }
        target.cued = on;
        self.pushMix();
    }

    pub fn cued(self: *Transport, index: usize) bool {
        const slot = self.slotAt(index) orelse return false;
        return slot.cued;
    }

    /// Kept off the master: muted, or cued to the headphones.
    pub fn offMaster(self: *Transport, index: usize) bool {
        const slot = self.slotAt(index) orelse return false;
        return isOffMaster(slot);
    }

    fn isOffMaster(slot: *const Slot) bool {
        return slot.muted or slot.cued;
    }

    /// Applies the lane's trim without restarting its decoder.
    pub fn setTrim(self: *Transport, index: usize, db: f32) void {
        const slot = self.slotAt(index) orelse return;
        slot.trim_db = std.math.clamp(db, -mixer.trim_max_db, mixer.trim_max_db);
        if (slot.playing) self.pushMix();
    }

    pub fn trim(self: *Transport, index: usize) f32 {
        const slot = self.slotAt(index) orelse return 0;
        return slot.trim_db;
    }

    /// The lane's live post-trim peak, for its meter.
    pub fn level(self: *Transport, index: usize) f32 {
        const slot = self.slotAt(index) orelse return 0;
        return self.output.level(self.output.context, slot.uid);
    }

    /// The lane's live spectrum, for the EQ panel.
    pub fn spectrum(self: *Transport, index: usize, out: []f32) void {
        const slot = self.slotAt(index) orelse {
            @memset(out, 0);
            return;
        };
        self.output.spectrum(self.output.context, slot.uid, out);
    }

    /// Changes every playing lane at one audio boundary.
    pub fn setTempo(self: *Transport, bpm: f32) void {
        if (@abs(bpm - self.bpm) < 0.0005) return;
        self.bpm = bpm;
        if (!self.anyPlaying()) {
            self.latchTempo(self.nowNs());
            return;
        }
        self.retune();
    }

    pub fn setKeylock(self: *Transport, keylock: bool) void {
        if (keylock == self.keylock) return;
        self.keylock = keylock;
        self.retune();
    }

    fn retune(self: *Transport) void {
        const now = self.nowNs();
        const at = self.retuneAt(now);
        for (self.slots.items) |*slot| {
            if (!slot.playing) continue;
            self.retuneSlot(slot, now, at);
        }
        self.pushMix();
    }

    /// A lone lane retunes at once; several hand over together on the next bar.
    fn retuneAt(self: *Transport, now: i128) i128 {
        return if (self.playingCount() > 1) self.nextBarAt(now) else 0;
    }

    /// Restarts a playing lane's decoder from its current pose on a fresh
    /// start time. Reusing a start time that already passed leaves the mixer
    /// skipping the lane for good while its playhead keeps moving.
    fn retuneSlot(self: *Transport, slot: *Slot, now: i128, at: i128) void {
        const keeps_seek = if (slot.pending) |handoff| handoff == .seek else false;
        if (at != 0 and slot.pending == null and self.loopWrapsBefore(slot, at)) {
            slot.retune_at = at;
            return;
        }
        if (!keeps_seek) {
            slot.pending = .{ .retune = self.retunePose(slot, if (at == 0) now else at) };
            slot.start_at_ns = at;
            slot.rejoin = at != 0;
            slot.retune_at = 0;
        }
        slot.restart = true;
        slot.loop_armed = false;
    }
    /// Where a retuned lane resumes at `at`: inside its loop when one is set.
    fn retunePose(self: *Transport, slot: *Slot, at: i128) f32 {
        const pose = self.beatAt(slot, at);
        if (slot.loop_end <= slot.loop_begin or pose < slot.loop_end) return pose;
        return slot.loop_begin + @mod(pose - slot.loop_begin, slot.loop_end - slot.loop_begin);
    }

    /// True when the loop wraps before `at`: handing over at `at` would let
    /// the outgoing pass run past the loop end.
    fn loopWrapsBefore(self: *Transport, slot: *Slot, at: i128) bool {
        const wrap_tolerance_beats = 0.01;
        if (!slot.start_latched or slot.loop_end <= slot.loop_begin) return false;
        return self.beatAt(slot, at) > slot.loop_end + wrap_tolerance_beats;
    }

    /// A deferred retune is staged once no wrap remains before its instant.
    fn deferredRetuneDue(self: *Transport, slot: *Slot, now: i128) bool {
        if (!slot.start_latched or slot.loop_armed) return false;
        if (slot.loop_end <= slot.loop_begin) return true;
        const remaining = slot.loop_end - self.beatAt(slot, now);
        const wrap_at = now + @as(i128, @intFromFloat(@as(f64, remaining) * 60 / self.clock_bpm * 1_000_000_000));
        return wrap_at >= slot.retune_at - start_grace_ns;
    }

    fn installRetune(self: *Transport, slot: *Slot) void {
        const at = self.joinAt(slot.retune_at);
        slot.retune_at = 0;
        slot.pending = .{ .retune = self.retunePose(slot, at) };
        slot.start_at_ns = at;
        slot.rejoin = true;
        slot.restart = true;
    }

    fn latchStart(self: *Transport, slot: *Slot, started: i128) void {
        if (slot.pending) |handoff| {
            const target = handoff.beat();
            if (slot.started_at_ns != null and started == slot.started_at_ns.?) return;
            retainPass(slot, started);
            slot.beat = target;
            slot.beat_raw = target;
            slot.pending = null;
            slot.loop_armed = false;
            slot.start_latched = false;
        }
        if (slot.start_latched and slot.loop_armed and slot.started_at_ns != null and started != slot.started_at_ns.?) {
            retainPass(slot, started);
            slot.beat = slot.loop_begin;
            slot.beat_raw = slot.loop_begin;
            slot.start_latched = false;
            slot.loop_armed = false;
        }
        if (!slot.start_latched) {
            if (!self.running) {
                self.running = true;
                self.clock_base_ns = started;
                self.clock_base_beat = 0;
                self.clock_bpm = self.bpm;
                self.previous_bpm = self.bpm;
            }
            if (slot.retune_at == 0) self.latchTempo(started);
            slot.start_latched = true;
            slot.started_master = self.masterBeatAt(started);
        }
        slot.started_at_ns = started;
    }

    fn retainPass(slot: *Slot, until_ns: i128) void {
        if (!slot.start_latched) return;
        slot.previous_pass = .{
            .beat = slot.beat,
            .started_master = slot.started_master,
            .until_ns = until_ns,
        };
    }

    fn latchTempo(self: *Transport, at: i128) void {
        if (self.clock_bpm == self.bpm) return;
        self.clock_base_beat = self.masterBeatAt(at);
        self.clock_base_ns = at;
        self.previous_bpm = self.clock_bpm;
        self.clock_bpm = self.bpm;
    }

    pub fn keylocked(self: *const Transport) bool {
        return self.keylock;
    }

    pub fn beat(self: *Transport, index: usize) f32 {
        const slot = self.slotAt(index) orelse return 0;
        if (!slot.playing) return slot.beat;
        return self.beatAt(slot, self.audibleNs());
    }

    /// The time the picture follows: the sample leaving the output, which a
    /// queued runway puts behind what was just handed over. Scheduling stays
    /// on `nowNs`, so bars, lane joins and loops keep their written times.
    pub fn audibleNs(self: *const Transport) i128 {
        const audible = self.clock.audibleNs orelse return self.nowNs();
        return audible(self.clock.context);
    }

    pub fn isPlaying(self: *Transport, index: usize) bool {
        const slot = self.slotAt(index) orelse return false;
        return slot.playing;
    }

    /// True for a lane the global pause stopped and its resume will restart.
    pub fn isHeld(self: *Transport, index: usize) bool {
        const slot = self.slotAt(index) orelse return false;
        return slot.held;
    }

    pub fn anyPlaying(self: *const Transport) bool {
        for (self.slots.items) |*slot| {
            if (slot.playing) return true;
        }
        return false;
    }

    fn playingCount(self: *const Transport) usize {
        var count: usize = 0;
        for (self.slots.items) |*slot| {
            if (slot.playing) count += 1;
        }
        return count;
    }

    /// Loops the lane back to `begin` when it reaches `end`, in beats from the
    /// start of the grid. Boundaries land on whole beats, so a loop can hold a
    /// single beat; a wrap mid-bar is fine, it only moves this lane.
    pub fn setLoop(self: *Transport, index: usize, begin: f32, end: f32) void {
        const slot = self.slotAt(index) orelse return;
        const from = @round(begin);
        const to = @round(end);
        if (to - from < 1 or from < 0) return;
        if (from >= slot.total_beats) return;
        slot.loop_begin = from;
        slot.loop_end = @min(to, slot.total_beats);
        slot.loop_armed = false;
    }

    pub fn clearLoop(self: *Transport, index: usize) void {
        const slot = self.slotAt(index) orelse return;
        slot.loop_begin = 0;
        slot.loop_end = 0;
        slot.loop_armed = false;
    }

    pub const Loop = struct { begin: f32, end: f32 };

    pub fn loopOf(self: *const Transport, index: usize) ?Loop {
        for (self.slots.items) |*slot| {
            if (slot.index != index or slot.loop_end <= slot.loop_begin) continue;
            return .{ .begin = slot.loop_begin, .end = slot.loop_end };
        }
        return null;
    }

    pub fn nowNs(self: *const Transport) i128 {
        return self.clock.nowNs(self.clock.context);
    }

    fn slotFor(self: *Transport, index: usize, info: LaneInfo) ?*Slot {
        // Identity is the crate position: the same track may appear twice, so
        // a track id alone cannot pick a lane.
        for (self.slots.items) |*slot| {
            if (slot.index != index or slot.track_id != info.track.id) continue;
            return slot;
        }
        return self.appendSlot(index, info.track.id);
    }

    fn appendSlot(self: *Transport, index: usize, track_id: u64) ?*Slot {
        self.slots.append(self.allocator, .{
            .uid = self.next_uid,
            .track_id = track_id,
            .index = index,
        }) catch return null;
        self.next_uid += 1;
        return &self.slots.items[self.slots.items.len - 1];
    }

    fn fill(self: *Transport, slot: *Slot, index: usize, info: LaneInfo) void {
        const grid_bpm: f32 = if (info.grid_bpm > 0) info.grid_bpm else 128;
        // A lane's rate is the master against its own grid, so a lane resolved
        // at a new grid needs a new mix even though the master never moved.
        const rate_changed = slot.playing and @abs(slot.grid_bpm - grid_bpm) > 0.0005;
        slot.index = index;
        slot.seen = true;
        slot.track_id = info.track.id;
        slot.track = info.track;
        slot.analysis = info.analysis;
        slot.grid_bpm = grid_bpm;
        slot.total_beats = info.total_beats;
        slot.offset = info.offset;
        slot.first_downbeat = info.first_downbeat;
        if (rate_changed) {
            const now = self.nowNs();
            self.retuneSlot(slot, now, self.retuneAt(now));
            self.pushMix();
        }
    }

    fn slotAt(self: *Transport, index: usize) ?*Slot {
        for (self.slots.items) |*slot| {
            if (slot.index == index) return slot;
        }
        return null;
    }

    fn beginStart(self: *Transport, slot: *Slot, join: Join, keep_beat: bool) void {
        if (slot.playing or slot.analysis == null) return;
        if (self.playingCount() >= max_lanes) return;
        if (!keep_beat) self.poseForStart(slot);
        const now = self.nowNs();
        // With lanes already waiting for their audio, there is no bar to join
        // yet; starting now would set this lane's grid at its own click time.
        slot.awaiting_clock = join != .now and !self.running and self.otherPlaying(slot);
        const start_at = self.joinAt(if (slot.awaiting_clock) 0 else switch (join) {
            .bar => self.barStartAt(now),
            .next_bar => self.nextBarAt(now),
            .now => 0,
        });
        slot.playing = true;
        slot.held = false;
        slot.start_latched = false;
        slot.retune_at = 0;
        slot.rejoin = join == .next_bar or (self.running and self.clock_bpm != self.bpm);
        slot.start_at_ns = start_at;
        self.pushMix();
    }

    fn joinAt(self: *const Transport, fallback: i128) i128 {
        if (self.clock_bpm == self.bpm) return fallback;
        for (self.slots.items) |slot| {
            if (slot.playing and slot.pending != null) return slot.start_at_ns;
        }
        return fallback;
    }

    /// Audio-clock time of the next master bar, or now when a bar is close
    /// enough that another bar of silence would be worse than a small offset.
    fn barStartAt(self: *Transport, now: i128) i128 {
        if (!self.running) return 0;
        const phase = @mod(self.masterBeatAt(now), 4);
        const wait: f32 = if (phase > 0.25) 4 - phase else 0;
        return now + @as(i128, @intFromFloat(@as(f64, wait) * 60 / self.clock_bpm * 1_000_000_000));
    }

    /// The next master bar in audio-clock time; zero when the clock is stopped.
    pub fn nextBarTime(self: *Transport) i128 {
        return self.nextBarAt(self.nowNs());
    }

    /// The first master bar strictly after `time_ns`; zero when stopped.
    pub fn nextBarAfter(self: *Transport, time_ns: i128) i128 {
        if (!self.running) return 0;
        const phase = @mod(self.masterBeatAt(time_ns), 4);
        const wait = 4 - phase;
        return time_ns + @as(i128, @intFromFloat(@as(f64, wait) * 60 / self.clock_bpm * 1_000_000_000));
    }

    /// The next master bar after `now`, never the current one: a lane rejoining
    /// mid-song must not land a fraction of a beat after the other lanes.
    /// Hands the next pass to the mixer before the loop point, so the decoder
    /// for the loop start is filled when the old one is cut. The pass that
    /// reaches an armed loop keeps its own schedule; one that arrives early
    /// folds back on the spot.
    fn wrapLoop(self: *Transport, slot: *Slot, now: i128) bool {
        const pose = self.beatAt(slot, now);
        const length = slot.loop_end - slot.loop_begin;
        const remaining = slot.loop_end - pose;

        // The wrap is staged: the mixer decodes the next pass beside the one
        // still sounding and hands over at the instant, so the playhead keeps
        // advancing to the loop end while that happens.
        if (slot.loop_armed) {
            if (now < slot.start_at_ns + start_grace_ns) return false;
            slot.loop_armed = false;
        }

        if (remaining <= 0) {
            const wrapped = slot.loop_begin + @mod(pose - slot.loop_begin, length);
            slot.beat = wrapped;
            slot.beat_raw = wrapped;
            slot.start_latched = false;
            slot.start_at_ns = now;
            slot.rejoin = false;
            slot.restart = true;
            slot.loop_armed = false;
            return true;
        }
        if (slot.loop_armed) return false;
        if (remaining * 60 / self.clock_bpm > loop_preroll_s) return false;

        // The instant the beat reaches the loop end, in this lane's own beats.
        const wrap_at = now + @as(i128, @intFromFloat(@as(f64, remaining) * 60 / self.clock_bpm * 1_000_000_000));
        slot.start_at_ns = wrap_at;
        slot.rejoin = true;
        slot.restart = true;
        slot.loop_armed = true;
        return true;
    }

    fn nextBarAt(self: *Transport, now: i128) i128 {
        if (!self.running) return 0;
        const phase = @mod(self.masterBeatAt(now), 4);
        const wait = 4 - phase;
        return now + @as(i128, @intFromFloat(@as(f64, wait) * 60 / self.clock_bpm * 1_000_000_000));
    }

    /// A start lands on a bar: two lanes whose bars sit at different beats are
    /// up to three beats apart for the whole song, whatever the clock does.
    fn poseForStart(self: *Transport, slot: *Slot) void {
        self.snapToBar(slot);
        if (slot.beat < slot.first_downbeat) {
            slot.beat = slot.first_downbeat;
            slot.beat_raw = slot.beat;
        }
    }

    fn otherPlaying(self: *const Transport, slot: *const Slot) bool {
        for (self.slots.items) |*other| {
            if (other == slot) continue;
            if (other.playing) return true;
        }
        return false;
    }

    fn finishAt(self: *Transport, slot: *Slot, now: i128) void {
        self.foldAt(slot, now);
        self.snapToBar(slot);
        slot.playing = false;
        slot.awaiting_clock = false;
        slot.start_latched = false;
    }

    fn foldAt(self: *Transport, slot: *Slot, now: i128) void {
        slot.beat = self.beatAt(slot, now);
        slot.beat_raw = slot.beat;
        slot.start_latched = false;
        slot.pending = null;
        slot.loop_armed = false;
        slot.previous_pass = null;
    }

    fn beatAt(self: *Transport, slot: *Slot, now: i128) f32 {
        if (!slot.playing or !slot.start_latched) return slot.beat;
        var base_beat = slot.beat;
        var started_master = slot.started_master;
        if (slot.previous_pass) |previous| {
            if (now < previous.until_ns) {
                base_beat = previous.beat;
                started_master = previous.started_master;
            }
        }
        const elapsed = @max(0, self.masterBeatAt(now) - started_master);
        return base_beat + elapsed;
    }

    fn masterBeatAt(self: *Transport, time_ns: i128) f32 {
        if (!self.running) return self.clock_base_beat;
        const elapsed = time_ns - self.clock_base_ns;
        const seconds: f64 = @as(f64, @floatFromInt(elapsed)) / 1_000_000_000;
        const rate = if (time_ns < self.clock_base_ns) self.previous_bpm else self.clock_bpm;
        return @max(0, self.clock_base_beat + @as(f32, @floatCast(seconds * rate / 60)));
    }

    fn stopClock(self: *Transport) void {
        if (!self.running) return;
        const now = self.nowNs();
        self.clock_base_beat = self.masterBeatAt(now);
        self.clock_base_ns = now;
        self.running = false;
    }

    fn snapToBar(self: *Transport, slot: *Slot) void {
        _ = self;
        const total = slot.total_beats;
        slot.beat_raw = std.math.clamp(slot.beat_raw, 0, total);
        const offset = slot.offset;
        const snapped = @round((slot.beat_raw + offset) / 4) * 4 - offset;
        // A rounded pose can sit past the last full bar of a short track.
        const last_bar = @max(0, @floor((total + offset) / 4) * 4 - offset);
        slot.beat = std.math.clamp(snapped, 0, last_bar);
        slot.beat_raw = slot.beat;
    }

    fn secondsAt(slot: *const Slot, at: f32) f64 {
        if (slot.analysis) |analysis| return analysis.beatTimeMs(at) / 1000;
        return @as(f64, at) * 60 / slot.grid_bpm;
    }

    fn spec(self: *const Transport, slot: *const Slot) mixer.Lane {
        return .{
            .uid = slot.uid,
            .track = slot.track,
            .start_s = secondsAt(slot, if (slot.pending) |handoff| handoff.beat() else if (slot.loop_armed) slot.loop_begin else slot.beat),
            .tempo = (if (slot.retune_at != 0) self.clock_bpm else self.bpm) / slot.grid_bpm,
            .eq = slot.eq,
            .muted = isOffMaster(slot),
            .cued = slot.cued,
            .trim_db = slot.trim_db,
            .keylock = self.keylock,
            .start_at_ns = slot.start_at_ns,
            .restart = slot.restart,
            .rejoin = slot.rejoin,
        };
    }

    fn pushMix(self: *Transport) void {
        var specs: [max_lanes]mixer.Lane = undefined;
        var count: usize = 0;
        var key: u64 = 1469598103934665603;
        for (self.slots.items) |*slot| {
            // A lane waiting for the clock has no start time to give the mixer.
            if (!slot.playing or slot.awaiting_clock) continue;
            if (count >= specs.len) break;
            const lane = self.spec(slot);
            specs[count] = lane;
            count += 1;
            key = mixHash(key, lane.uid);
            key = mixHash(key, @bitCast(lane.start_s));
            key = mixHash(key, @as(u32, @bitCast(lane.tempo)));
            key = hashEq(key, lane.eq);
            key = mixHash(key, @intFromBool(lane.muted));
            key = mixHash(key, @intFromBool(lane.cued));
            key = mixHash(key, @as(u32, @bitCast(lane.trim_db)));
            key = mixHash(key, @intFromBool(lane.keylock));
            key = mixHash(key, @intFromBool(lane.restart));
            key = mixHash(key, @intFromBool(lane.rejoin));
            key = mixHash(key, @as(u64, @intCast(@max(0, lane.start_at_ns) / 1_000_000)));
        }
        if (count == 0) {
            if (self.mixed) self.output.stop(self.output.context);
            self.mixed = false;
            self.mix_key = 0;
            return;
        }
        if (self.mixed and key == self.mix_key) return;
        self.output.play(self.output.context, specs[0..count]);
        self.mixed = true;
        self.mix_key = key;
        for (self.slots.items) |*slot| slot.restart = false;
    }

    fn mixHash(seed: u64, value: u64) u64 {
        return (seed ^ value) *% 1099511628211;
    }

    fn hashEq(seed: u64, eq: mixer.EqParams) u64 {
        var key = seed;
        for (eq.gain_db) |gain| key = mixHash(key, @as(u32, @bitCast(gain)));
        for (eq.freq_hz) |hz| key = mixHash(key, @as(u32, @bitCast(hz)));
        for (eq.q) |q| key = mixHash(key, @as(u32, @bitCast(q)));
        return key;
    }
};

/// Rounds the audible pose to the nearest beat. `beat_raw` keeps the sub-beat
/// remainder so slow drags still accumulate instead of sticking.
fn snapToBeat(slot: *Slot) void {
    slot.beat = @round(slot.beat_raw);
}

test {
    _ = std.testing.refAllDecls(@This());
}

const testing = std.testing;

var test_waveform = [_]u8{0};

var test_beats: [16]analysis_mod.Beat = blk: {
    var beats: [16]analysis_mod.Beat = undefined;
    for (&beats, 0..) |*beat, i| {
        beat.* = .{
            .time_ms = @intCast(i * 500),
            .bpm = 120,
            .position = @intCast(i % 4 + 1),
        };
    }
    break :blk beats;
};

const test_analysis = analysis_mod.Analysis{
    .bands = &.{},
    .beats = &test_beats,
    .waveform = &test_waveform,
    .peak = 0,
};

fn laneInfo(id: u64) LaneInfo {
    return .{
        .track = .{ .id = id, .title = "", .artist = "" },
        .analysis = &test_analysis,
        .grid_bpm = 120,
        .total_beats = 16,
        .offset = 0,
        .first_downbeat = 0,
    };
}

const TestClock = struct {
    now: i128 = 0,
    /// What the output is playing, when it trails what was written.
    audible: ?i128 = null,

    fn nowNs(context: *anyopaque) i128 {
        const self: *TestClock = @ptrCast(@alignCast(context));
        return self.now;
    }

    fn audibleNs(context: *anyopaque) i128 {
        const self: *TestClock = @ptrCast(@alignCast(context));
        return self.audible orelse self.now;
    }

    fn clock(self: *TestClock) Clock {
        return .{
            .context = self,
            .nowNs = nowNs,
            .audibleNs = if (self.audible != null) audibleNs else null,
        };
    }
};

const FakeEntry = struct {
    uid: u64 = 0,
    track_id: u64 = 0,
    state: mixer.LaneState = .missing,
    start_s: f64 = 0,
    tempo: f32 = 0,
    keylock: bool = false,
    level: f32 = 0,
};

const FakeOutput = struct {
    lanes: [max_lanes]mixer.Lane = undefined,
    count: usize = 0,
    plays: usize = 0,
    stops: usize = 0,
    entries: [max_lanes]FakeEntry = @splat(.{}),

    fn output(self: *FakeOutput) Output {
        return .{
            .context = self,
            .play = play,
            .stop = stop,
            .laneState = laneState,
            .spectrum = spectrum,
            .level = level,
        };
    }

    fn spectrum(_: *anyopaque, _: u64, out: []f32) void {
        @memset(out, 0);
    }

    fn level(context: *anyopaque, uid: u64) f32 {
        const self: *FakeOutput = @ptrCast(@alignCast(context));
        const entry = self.find(uid) orelse return 0;
        return entry.level;
    }

    fn play(context: *anyopaque, lanes: []const mixer.Lane) void {
        const self: *FakeOutput = @ptrCast(@alignCast(context));
        self.plays += 1;
        self.count = lanes.len;
        for (lanes, 0..) |lane, i| self.lanes[i] = lane;
        for (&self.entries) |*entry| {
            if (entry.uid == 0) continue;
            var kept = false;
            for (lanes) |lane| {
                if (lane.uid != entry.uid) continue;
                kept = true;
                break;
            }
            if (!kept) entry.* = .{};
        }
        for (lanes) |lane| {
            const entry = self.find(lane.uid) orelse self.freeEntry();
            const restarted = lane.restart or entry.uid != lane.uid or
                @abs(entry.start_s - lane.start_s) >= 0.001 or
                entry.tempo != lane.tempo or entry.keylock != lane.keylock;
            if (restarted) entry.* = .{
                .uid = lane.uid,
                .track_id = lane.track.id,
                .state = .pending,
                .start_s = lane.start_s,
                .tempo = lane.tempo,
                .keylock = lane.keylock,
            };
        }
    }

    fn stop(context: *anyopaque) void {
        const self: *FakeOutput = @ptrCast(@alignCast(context));
        self.stops += 1;
        self.count = 0;
        self.entries = @splat(.{});
    }

    fn laneState(context: *anyopaque, uid: u64) mixer.LaneState {
        const self: *FakeOutput = @ptrCast(@alignCast(context));
        for (&self.entries) |*entry| {
            if (entry.uid != uid) continue;
            return entry.state;
        }
        return .missing;
    }

    /// Simulates the decoder producing its first samples.
    fn markStarted(self: *FakeOutput, track_id: u64, at_ns: i128) void {
        const entry = self.findByTrack(track_id) orelse return;
        entry.state = .{ .started = at_ns };
    }

    fn markStartedUid(self: *FakeOutput, uid: u64, at_ns: i128) void {
        const entry = self.find(uid) orelse return;
        entry.state = .{ .started = at_ns };
    }

    fn markEnded(self: *FakeOutput, track_id: u64) void {
        const entry = self.findByTrack(track_id) orelse return;
        entry.state = .ended;
    }

    fn find(self: *FakeOutput, uid: u64) ?*FakeEntry {
        for (&self.entries) |*entry| {
            if (entry.uid == uid) return entry;
        }
        return null;
    }

    fn findByTrack(self: *FakeOutput, track_id: u64) ?*FakeEntry {
        for (&self.entries) |*entry| {
            if (entry.track_id == track_id) return entry;
        }
        return null;
    }

    fn freeEntry(self: *FakeOutput) *FakeEntry {
        for (&self.entries) |*entry| {
            if (entry.uid == 0) return entry;
        }
        return &self.entries[0];
    }

    fn playingLane(self: *FakeOutput, track_id: u64) ?mixer.Lane {
        for (self.lanes[0..self.count]) |lane| {
            if (lane.track.id == track_id) return lane;
        }
        return null;
    }
};

fn expectApprox(expected: f32, actual: f32) !void {
    try testing.expect(@abs(expected - actual) < 0.01);
}

fn setup(fake: *FakeOutput, clock: *TestClock) Transport {
    var t = Transport.init(testing.allocator, fake.output(), clock.clock());
    t.setTempo(120);
    return t;
}

test "cold start waits for audio and advances from its own clock" {
    var fake = FakeOutput{};
    var clock = TestClock{};
    var t = setup(&fake, &clock);
    defer t.deinit();

    t.beginSync();
    t.resolve(0, laneInfo(1));
    t.resolve(1, laneInfo(2));
    t.endSync();
    t.startAll();

    try testing.expectEqual(@as(usize, 1), fake.plays);
    try testing.expectEqual(@as(usize, 2), fake.count);
    try testing.expect(t.anyPlaying());

    clock.now = 500_000_000;
    t.sync();
    try expectApprox(0, t.beat(0));

    fake.markStarted(1, 1_000_000_000);
    fake.markStarted(2, 1_000_000_000);
    t.sync();
    clock.now = 2_500_000_000;
    t.sync();
    // 1.5 s at 120 BPM.
    try expectApprox(3, t.beat(0));
    try expectApprox(3, t.beat(1));
}

test "the playhead follows the output queue, scheduling does not" {
    var fake = FakeOutput{};
    var clock = TestClock{ .audible = 0 };
    var t = setup(&fake, &clock);
    defer t.deinit();

    t.beginSync();
    t.resolve(0, laneInfo(1));
    t.endSync();
    t.startAll();
    fake.markStarted(1, 0);
    t.sync();

    clock.now = 2_000_000_000;
    clock.audible = clock.now;
    t.sync();
    try expectApprox(4, t.beat(0));

    // A 100 ms runway still queued: the picture lags a fifth of a beat at 120.
    clock.audible = clock.now - 100_000_000;
    try expectApprox(3.8, t.beat(0));
    try testing.expectEqual(@as(i128, 2_000_000_000), t.nowNs());
}

test "mute reaches the mixer lane and the beat keeps advancing" {
    var fake = FakeOutput{};
    var clock = TestClock{};
    var t = setup(&fake, &clock);
    defer t.deinit();

    t.beginSync();
    t.resolve(0, laneInfo(1));
    t.endSync();
    t.startAll();

    fake.markStarted(1, 0);
    clock.now = 1_000_000_000;
    t.sync();
    const before = fake.playingLane(1) orelse return error.NoLane;
    try testing.expect(!before.muted);
    try expectApprox(2, t.beat(0));

    t.setMute(0, true);
    const muted = fake.playingLane(1) orelse return error.NoLane;
    try testing.expect(muted.muted);
    try testing.expect(@abs(before.start_s - muted.start_s) < 1e-9);
    try testing.expect(t.isPlaying(0));
    try expectApprox(2, t.beat(0));

    clock.now = 1_500_000_000;
    t.sync();
    try expectApprox(3, t.beat(0));

    t.setMute(0, false);
    const unmuted = fake.playingLane(1) orelse return error.NoLane;
    try testing.expect(!unmuted.muted);
}

test "cueing a lane mutes it on the master until uncued, unless muted on its own" {
    var fake = FakeOutput{};
    var clock = TestClock{};
    var t = setup(&fake, &clock);
    defer t.deinit();

    t.beginSync();
    t.resolve(0, laneInfo(1));
    t.resolve(1, laneInfo(2));
    t.endSync();
    t.startAll();

    t.setCue(0, true);
    const first = fake.playingLane(1) orelse return error.NoLane;
    try testing.expect(first.cued and first.muted);
    try testing.expect(!t.muted(0));

    t.setMute(1, true);
    t.setCue(1, true);
    const previous = fake.playingLane(1) orelse return error.NoLane;
    const second = fake.playingLane(2) orelse return error.NoLane;
    try testing.expect(!previous.cued and !previous.muted);
    try testing.expect(second.cued and second.muted);

    t.setCue(1, false);
    const uncued = fake.playingLane(2) orelse return error.NoLane;
    try testing.expect(!uncued.cued and uncued.muted);
}

test "a global pause holds every lane on the beat it reached" {
    var fake = FakeOutput{};
    var clock = TestClock{};
    var t = setup(&fake, &clock);
    defer t.deinit();

    t.beginSync();
    t.resolve(0, laneInfo(1));
    t.resolve(1, laneInfo(2));
    t.endSync();
    t.startAll();

    fake.markStarted(1, 0);
    fake.markStarted(2, 0);
    clock.now = 1_000_000_000;
    t.sync();
    try expectApprox(2, t.beat(0));
    try expectApprox(2, t.beat(1));

    t.pauseAll();
    try testing.expect(!t.anyPlaying());
    try testing.expectEqual(@as(usize, 1), fake.stops);
    try expectApprox(2, t.beat(0));

    clock.now = 5_000_000_000;
    t.sync();
    try expectApprox(2, t.beat(0));
    try expectApprox(2, t.beat(1));

    t.resumeAll();
    try testing.expect(t.anyPlaying());
    const resumed = fake.playingLane(1) orelse return error.NoLane;
    try expectApprox(1.0, @floatCast(resumed.start_s));

    fake.markStarted(1, 5_000_000_000);
    fake.markStarted(2, 5_000_000_000);
    t.sync();
    clock.now = 5_500_000_000;
    t.sync();
    try expectApprox(3, t.beat(0));
}

test "late join waits for the next bar and starts pending" {
    var fake = FakeOutput{};
    var clock = TestClock{};
    var t = setup(&fake, &clock);
    defer t.deinit();

    t.beginSync();
    t.resolve(0, laneInfo(1));
    t.resolve(1, laneInfo(2));
    t.endSync();

    t.start(0, .now);
    fake.markStarted(1, 0);
    t.sync();

    clock.now = 1_500_000_000;
    t.sync();
    try expectApprox(3, t.beat(0));

    t.start(1, .bar);
    const joining = fake.playingLane(2) orelse return error.NoLane;
    // One beat until the next bar, at 120 BPM: half a second.
    try testing.expectEqual(@as(i128, 2_000_000_000), joining.start_at_ns);
    try expectApprox(0, t.beat(1));

    clock.now = 1_900_000_000;
    t.sync();
    try expectApprox(0, t.beat(1));

    fake.markStarted(2, 2_000_000_000);
    t.sync();
    clock.now = 2_500_000_000;
    t.sync();
    try expectApprox(1, t.beat(1));
}

test "a scrubbed lane still starts on a bar" {
    var fake = FakeOutput{};
    var clock = TestClock{};
    var t = setup(&fake, &clock);
    defer t.deinit();

    t.beginSync();
    t.resolve(0, laneInfo(1));
    t.endSync();

    t.seek(0, 8);
    t.dragBeats(0, 1.4);
    try expectApprox(9, t.beat(0));

    t.start(0, .next_bar);
    const lane = fake.playingLane(1) orelse return error.NoLane;
    // Beat 9 snaps back to the bar at beat 8, one second into the file.
    try expectApprox(4.0, @floatCast(lane.start_s));
}

test "a lane asked for a bar before the clock waits for it" {
    var fake = FakeOutput{};
    var clock = TestClock{};
    var t = setup(&fake, &clock);
    defer t.deinit();

    t.beginSync();
    t.resolve(0, laneInfo(1));
    t.resolve(1, laneInfo(2));
    t.endSync();

    // The first lane starts at once: there is nothing to sync against yet.
    t.start(0, .next_bar);
    clock.now = 50_000_000;
    t.start(1, .next_bar);
    try testing.expectEqual(@as(usize, 1), fake.count);

    // The first lane becomes audible at 300 ms; the second must not start at
    // its own click time but on the bar the clock now defines.
    fake.markStarted(1, 300_000_000);
    clock.now = 350_000_000;
    t.sync();

    const joining = fake.playingLane(2) orelse return error.NoLane;
    // Beat 0.1 of the clock: 3.9 beats until the bar, at 120 BPM.
    try testing.expect(@abs(joining.start_at_ns - 2_300_000_000) < 1_000_000);
}

test "stopping a pending cold start cannot be restarted by late audio" {
    var fake = FakeOutput{};
    var clock = TestClock{};
    var t = setup(&fake, &clock);
    defer t.deinit();

    t.beginSync();
    t.resolve(0, laneInfo(1));
    t.endSync();
    t.start(0, .now);
    try testing.expect(t.anyPlaying());

    t.stop(0);
    try testing.expect(!t.anyPlaying());
    try testing.expectEqual(@as(usize, 1), fake.stops);

    fake.markStarted(1, 0);
    clock.now = 1_000_000_000;
    t.sync();
    try testing.expect(!t.anyPlaying());
    try expectApprox(0, t.beat(0));
    try testing.expectEqual(@as(usize, 1), fake.plays);
}

test "jog stops, then resumes at the jogged beat without a bar wait" {
    var fake = FakeOutput{};
    var clock = TestClock{};
    var t = setup(&fake, &clock);
    defer t.deinit();

    t.beginSync();
    t.resolve(0, laneInfo(1));
    t.endSync();
    t.start(0, .now);
    fake.markStarted(1, 0);
    t.sync();

    clock.now = 1_000_000_000;
    t.sync();
    try expectApprox(2, t.beat(0));

    t.jogPause(0, .now);
    try testing.expect(!t.isPlaying(0));
    try expectApprox(2, t.beat(0));
    try testing.expectEqual(@as(usize, 1), fake.stops);

    t.jogResume();
    const resumed = fake.playingLane(1) orelse return error.NoLane;
    try testing.expectEqual(@as(i128, 0), resumed.start_at_ns);
    try expectApprox(1.0, @floatCast(resumed.start_s));
    try expectApprox(2, t.beat(0));

    fake.markStarted(1, 2_000_000_000);
    t.sync();
    clock.now = 2_250_000_000;
    t.sync();
    try expectApprox(2.5, t.beat(0));
}

test "jog release without a drag resumes on the nearest beat" {
    var fake = FakeOutput{};
    var clock = TestClock{};
    var t = setup(&fake, &clock);
    defer t.deinit();

    t.beginSync();
    t.resolve(0, laneInfo(1));
    t.endSync();
    t.start(0, .now);
    fake.markStarted(1, 0);
    t.sync();

    clock.now = 1_100_000_000;
    t.sync();
    try expectApprox(2.2, t.beat(0));

    t.jogPause(0, .now);
    try expectApprox(2, t.beat(0));

    t.jogResume();
    const resumed = fake.playingLane(1) orelse return error.NoLane;
    try expectApprox(1.0, @floatCast(resumed.start_s));
    try expectApprox(2, t.beat(0));
}

test "jog drag keeps sub-beat movement until the release snaps it" {
    var fake = FakeOutput{};
    var clock = TestClock{};
    var t = setup(&fake, &clock);
    defer t.deinit();

    t.beginSync();
    t.resolve(0, laneInfo(1));
    t.endSync();
    t.start(0, .now);
    fake.markStarted(1, 0);
    t.sync();

    clock.now = 1_100_000_000;
    t.sync();

    t.jogPause(0, .now);
    t.dragBeats(0, 0.2);
    try expectApprox(2, t.beat(0));
    t.dragBeats(0, 0.2);
    try expectApprox(3, t.beat(0));

    t.jogResume();
    const resumed = fake.playingLane(1) orelse return error.NoLane;
    try expectApprox(1.5, @floatCast(resumed.start_s));
}

test "preview click while playing joins the next master bar" {
    var fake = FakeOutput{};
    var clock = TestClock{};
    var t = setup(&fake, &clock);
    defer t.deinit();

    t.beginSync();
    t.resolve(0, laneInfo(1));
    t.endSync();
    t.start(0, .now);
    fake.markStarted(1, 0);
    t.sync();

    clock.now = 500_000_000;
    t.sync();
    t.seek(0, 8);

    const resumed = fake.playingLane(1) orelse return error.NoLane;
    try expectApprox(4.0, @floatCast(resumed.start_s));
    try testing.expect(@abs(@as(i128, 2_000_000_000) - resumed.start_at_ns) < 1_000);
}

test "preview drag release joins the next master bar" {
    var fake = FakeOutput{};
    var clock = TestClock{};
    var t = setup(&fake, &clock);
    defer t.deinit();

    t.beginSync();
    t.resolve(0, laneInfo(1));
    t.resolve(1, laneInfo(2));
    t.endSync();
    t.start(0, .now);
    t.start(1, .now);
    fake.markStarted(1, 0);
    fake.markStarted(2, 0);
    t.sync();

    clock.now = 500_000_000;
    t.sync();
    t.jogPause(0, .bar);
    t.dragBar(0, 2);
    t.jogResume();

    const resumed = fake.playingLane(1) orelse return error.NoLane;
    try expectApprox(2.0, @floatCast(resumed.start_s));
    try testing.expect(@abs(@as(i128, 2_000_000_000) - resumed.start_at_ns) < 1_000);
}

test "a seek just after a bar waits for the next one" {
    var fake = FakeOutput{};
    var clock = TestClock{};
    var t = setup(&fake, &clock);
    defer t.deinit();

    t.beginSync();
    t.resolve(0, laneInfo(1));
    t.endSync();
    t.start(0, .now);
    fake.markStarted(1, 0);
    t.sync();

    // 0.1 of a beat after the master bar: close enough for a joint start, not
    // for one lane rejoining the others.
    clock.now = 50_000_000;
    t.sync();
    t.seek(0, 8);

    const resumed = fake.playingLane(1) orelse return error.NoLane;
    try testing.expect(@abs(@as(i128, 2_000_000_000) - resumed.start_at_ns) < 1_000);
}

test "a rejoin that misses its bar moves to the next bar" {
    var fake = FakeOutput{};
    var clock = TestClock{};
    var t = setup(&fake, &clock);
    defer t.deinit();

    t.beginSync();
    t.resolve(0, laneInfo(1));
    t.resolve(1, laneInfo(2));
    t.endSync();
    t.start(0, .now);
    t.start(1, .now);
    fake.markStarted(1, 0);
    fake.markStarted(2, 0);
    t.sync();

    clock.now = 500_000_000;
    t.sync();
    t.seek(0, 8);
    // The restarted decoder has not prefilled by its bar.
    clock.now = 2_150_000_000;
    t.sync();

    const resumed = fake.playingLane(1) orelse return error.NoLane;
    try testing.expect(@abs(@as(i128, 4_000_000_000) - resumed.start_at_ns) < 1_000);
}

test "a busy probe does not move a rejoin" {
    var fake = FakeOutput{};
    var clock = TestClock{};
    var t = setup(&fake, &clock);
    defer t.deinit();

    t.beginSync();
    t.resolve(0, laneInfo(1));
    t.resolve(1, laneInfo(2));
    t.endSync();
    t.start(0, .now);
    t.start(1, .now);
    fake.markStarted(1, 0);
    fake.markStarted(2, 0);
    t.sync();

    clock.now = 500_000_000;
    t.sync();
    t.seek(0, 8);

    const probe = fake.find(1) orelse return error.NoLane;
    probe.state = .busy;
    clock.now = 2_050_000_000;
    t.sync();

    const resumed = fake.playingLane(1) orelse return error.NoLane;
    try testing.expect(@abs(@as(i128, 2_000_000_000) - resumed.start_at_ns) < 1_000);
}

test "a joint start keeps its bar while the decoder prefills" {
    var fake = FakeOutput{};
    var clock = TestClock{};
    var t = setup(&fake, &clock);
    defer t.deinit();

    t.beginSync();
    t.resolve(0, laneInfo(1));
    t.resolve(1, laneInfo(2));
    t.endSync();
    t.start(0, .now);
    fake.markStarted(1, 0);
    t.sync();

    clock.now = 500_000_000;
    t.sync();
    t.start(1, .bar);
    clock.now = 2_050_000_000;
    t.sync();

    const resumed = fake.playingLane(2) orelse return error.NoLane;
    try testing.expect(@abs(@as(i128, 2_000_000_000) - resumed.start_at_ns) < 1_000);
}

test "a group start starts only the given lanes" {
    var fake = FakeOutput{};
    var clock = TestClock{};
    var t = setup(&fake, &clock);
    defer t.deinit();

    t.beginSync();
    for (0..6) |index| t.resolve(index, laneInfo(index + 1));
    t.endSync();

    _ = t.startGroup(&.{ 1, 3, 4, 5 });
    try testing.expect(!t.isPlaying(0));
    try testing.expect(t.isPlaying(1));
    try testing.expect(!t.isPlaying(2));
    try testing.expect(t.isPlaying(3));
    try testing.expect(t.isPlaying(4));
    try testing.expect(t.isPlaying(5));
}

test "the bar after a time skips the coming bar" {
    var fake = FakeOutput{};
    var clock = TestClock{};
    var t = setup(&fake, &clock);
    defer t.deinit();

    t.beginSync();
    t.resolve(0, laneInfo(1));
    t.endSync();
    t.start(0, .now);
    fake.markStarted(1, 0);
    t.sync();

    clock.now = 500_000_000;
    t.sync();
    const mid = t.nextBarAfter(clock.now);
    try testing.expect(@abs(@as(i128, 2_000_000_000) - mid) < 1_000);

    // Exactly on a bar, the next one is a full bar away.
    const on_bar = t.nextBarAfter(2_000_000_000);
    try testing.expect(@abs(@as(i128, 4_000_000_000) - on_bar) < 1_000);
}

test "presets reach the mixer and moving a node clears them" {
    var fake = FakeOutput{};
    var clock = TestClock{};
    var t = setup(&fake, &clock);
    defer t.deinit();

    t.beginSync();
    t.resolve(0, laneInfo(1));
    t.endSync();
    t.start(0, .now);
    fake.markStarted(1, 0);
    t.sync();

    t.setEqPreset(0, .lpf);
    const shaped = fake.playingLane(1) orelse return error.NoLane;
    try expectApprox(-mixer.eq_max_gain_db, shaped.eq.gain_db[2]);
    try testing.expectEqual(mixer.EqPreset.lpf, t.eqPreset(0));

    t.setEqNode(0, 2, 3, 4000);
    const moved = fake.playingLane(1) orelse return error.NoLane;
    try expectApprox(3, moved.eq.gain_db[2]);
    try expectApprox(4000, moved.eq.freq_hz[2]);
    try testing.expectEqual(mixer.EqPreset.none, t.eqPreset(0));
}

test "trim reaches the mixer lane without restarting it" {
    var fake = FakeOutput{};
    var clock = TestClock{};
    var t = setup(&fake, &clock);
    defer t.deinit();

    t.beginSync();
    t.resolve(0, laneInfo(1));
    t.endSync();
    t.start(0, .now);
    fake.markStarted(1, 0);
    t.sync();

    clock.now = 500_000_000;
    t.sync();
    const before = (fake.playingLane(1) orelse return error.NoLane).start_s;
    t.setTrim(0, -6);

    const lane = fake.playingLane(1) orelse return error.NoLane;
    try expectApprox(-6, lane.trim_db);
    try expectApprox(@floatCast(before), @floatCast(lane.start_s));
    try testing.expectEqual(@as(usize, 2), fake.plays);
    const entry = fake.findByTrack(1) orelse return error.NoLane;
    try testing.expectEqual(mixer.LaneState{ .started = 0 }, entry.state);

    fake.findByTrack(1).?.level = 0.5;
    try expectApprox(0.5, t.level(0));
}

test "tempo change folds the position before restarting" {
    var fake = FakeOutput{};
    var clock = TestClock{};
    var t = setup(&fake, &clock);
    defer t.deinit();

    t.beginSync();
    t.resolve(0, laneInfo(1));
    t.endSync();
    t.start(0, .now);
    fake.markStarted(1, 0);
    t.sync();

    clock.now = 1_000_000_000;
    t.sync();
    try expectApprox(2, t.beat(0));

    // The only lane restarts at once; its position is carried, not reset.
    t.setTempo(240);
    try expectApprox(2, t.beat(0));
    const retuned = fake.playingLane(1) orelse return error.NoLane;
    try expectApprox(2.0, retuned.tempo);
    try expectApprox(1.0, @floatCast(retuned.start_s));

    fake.markStarted(1, 1_500_000_000);
    t.sync();
    clock.now = 1_750_000_000;
    t.sync();
    // A quarter second at 240 BPM.
    try expectApprox(3, t.beat(0));
}

test "EQ changes reach the running mixer without release or restart" {
    var fake = FakeOutput{};
    var clock = TestClock{};
    var t = setup(&fake, &clock);
    defer t.deinit();

    t.beginSync();
    t.resolve(0, laneInfo(1));
    t.endSync();
    t.start(0, .now);
    fake.markStarted(1, 0);
    t.sync();

    clock.now = 1_000_000_000;
    t.sync();
    const before = fake.playingLane(1) orelse return error.NoLane;
    const start_before = before.start_s;

    t.setEqGain(0, 1, 6);
    const boosted = fake.playingLane(1) orelse return error.NoLane;
    try expectApprox(6, boosted.eq.gain_db[1]);
    try expectApprox(@floatCast(start_before), @floatCast(boosted.start_s));
    try testing.expect(!boosted.restart);
    try expectApprox(2, t.beat(0));

    clock.now = 1_500_000_000;
    t.sync();
    try expectApprox(3, t.beat(0));
}

test "decoder end stops the lane on a bar" {
    var fake = FakeOutput{};
    var clock = TestClock{};
    var t = setup(&fake, &clock);
    defer t.deinit();

    t.beginSync();
    t.resolve(0, laneInfo(1));
    t.endSync();
    t.start(0, .now);
    fake.markStarted(1, 0);
    t.sync();

    clock.now = 1_000_000_000;
    t.sync();
    try expectApprox(2, t.beat(0));

    fake.markEnded(1);
    t.sync();
    try testing.expect(!t.anyPlaying());
    // 2 beats folded to the nearest bar.
    try expectApprox(4, t.beat(0));
    try testing.expectEqual(@as(usize, 1), fake.stops);
}

test "removing a playing lane leaves the others running" {
    var fake = FakeOutput{};
    var clock = TestClock{};
    var t = setup(&fake, &clock);
    defer t.deinit();

    t.beginSync();
    t.resolve(0, laneInfo(1));
    t.resolve(1, laneInfo(2));
    t.endSync();
    t.startAll();
    fake.markStarted(1, 0);
    fake.markStarted(2, 0);
    t.sync();

    clock.now = 1_000_000_000;
    t.sync();

    t.remove(1);
    t.beginSync();
    t.resolve(0, laneInfo(1));
    t.endSync();

    try testing.expect(t.isPlaying(0));
    try testing.expectEqual(@as(usize, 1), fake.count);
    clock.now = 1_500_000_000;
    t.sync();
    try expectApprox(3, t.beat(0));
}

test "more crate lanes than mixer slots can play when others stop" {
    var fake = FakeOutput{};
    var clock = TestClock{};
    var t = setup(&fake, &clock);
    defer t.deinit();

    t.beginSync();
    for (0..9) |index| t.resolve(index, laneInfo(@intCast(index)));
    t.endSync();

    t.startAll();
    try testing.expectEqual(@as(usize, max_lanes), fake.count);
    try testing.expect(!t.isPlaying(8));

    t.stop(0);
    t.start(8, .now);
    try testing.expect(t.isPlaying(8));
    try testing.expectEqual(@as(usize, max_lanes), fake.count);
}

test "duplicate crate tracks keep separate playback state" {
    var fake = FakeOutput{};
    var clock = TestClock{};
    var t = setup(&fake, &clock);
    defer t.deinit();

    t.beginSync();
    t.resolve(0, laneInfo(7));
    t.resolve(1, laneInfo(7));
    t.endSync();

    t.startAll();
    try testing.expectEqual(@as(usize, 2), fake.count);
    const first = fake.lanes[0];
    const second = fake.lanes[1];
    try testing.expect(first.uid != second.uid);

    fake.markStartedUid(first.uid, 0);
    fake.markStartedUid(second.uid, 0);
    t.sync();
    clock.now = 1_000_000_000;
    t.sync();
    try expectApprox(2, t.beat(0));
    try expectApprox(2, t.beat(1));

    t.stop(1);
    try testing.expect(t.isPlaying(0));
    try testing.expect(!t.isPlaying(1));
}

fn laneInfoBars(id: u64, total: f32, offset: f32) LaneInfo {
    var info = laneInfo(id);
    info.total_beats = total;
    info.offset = offset;
    return info;
}

test "move keeps playback on the moved lane" {
    var fake = FakeOutput{};
    var clock = TestClock{};
    var t = setup(&fake, &clock);
    defer t.deinit();

    t.beginSync();
    t.resolve(0, laneInfo(1));
    t.resolve(1, laneInfo(2));
    t.resolve(2, laneInfo(3));
    t.endSync();
    t.start(0, .now);
    fake.markStarted(1, 0);
    t.sync();
    clock.now = 1_000_000_000;
    t.sync();
    try expectApprox(2, t.beat(0));

    t.move(0, 3);
    t.beginSync();
    t.resolve(0, laneInfo(2));
    t.resolve(1, laneInfo(3));
    t.resolve(2, laneInfo(1));
    t.endSync();

    try testing.expect(t.isPlaying(2));
    try testing.expect(!t.isPlaying(0));
    try testing.expectEqual(@as(usize, 1), fake.count);
    clock.now = 1_500_000_000;
    t.sync();
    try expectApprox(3, t.beat(2));
}

test "bar snap caps at the last full bar of a short track" {
    var fake = FakeOutput{};
    var clock = TestClock{};
    var t = setup(&fake, &clock);
    defer t.deinit();

    t.beginSync();
    t.resolve(0, laneInfoBars(1, 14, 0));
    t.resolve(1, laneInfoBars(2, 15, 0));
    t.resolve(2, laneInfoBars(3, 14, 1));
    t.resolve(3, laneInfoBars(4, 15, 1));
    t.endSync();

    t.seek(0, 13.9);
    t.seek(1, 14.9);
    t.seek(2, 13.9);
    t.seek(3, 14.9);
    try expectApprox(12, t.beat(0));
    try expectApprox(12, t.beat(1));
    try expectApprox(11, t.beat(2));
    try expectApprox(15, t.beat(3));
}

test "removing one of two duplicate tracks keeps the other playing" {
    var fake = FakeOutput{};
    var clock = TestClock{};
    var t = setup(&fake, &clock);
    defer t.deinit();

    t.beginSync();
    t.resolve(0, laneInfo(7));
    t.resolve(1, laneInfo(7));
    t.endSync();
    t.startAll();
    const first_uid = fake.lanes[0].uid;
    const second_uid = fake.lanes[1].uid;
    fake.markStartedUid(first_uid, 0);
    fake.markStartedUid(second_uid, 0);
    t.sync();
    clock.now = 1_000_000_000;
    t.sync();
    try expectApprox(2, t.beat(0));
    try expectApprox(2, t.beat(1));

    t.remove(0);
    t.beginSync();
    t.resolve(0, laneInfo(7));
    t.endSync();

    try testing.expect(t.isPlaying(0));
    try testing.expectEqual(@as(usize, 1), fake.count);
    try testing.expectEqual(second_uid, fake.lanes[0].uid);
    clock.now = 1_500_000_000;
    t.sync();
    try expectApprox(3, t.beat(0));
}

test "inserting before a playing duplicate shifts it, not its state" {
    var fake = FakeOutput{};
    var clock = TestClock{};
    var t = setup(&fake, &clock);
    defer t.deinit();

    t.beginSync();
    t.resolve(0, laneInfo(7));
    t.endSync();
    t.start(0, .now);
    const playing_uid = fake.lanes[0].uid;
    fake.markStartedUid(playing_uid, 0);
    t.sync();
    clock.now = 1_000_000_000;
    t.sync();
    try expectApprox(2, t.beat(0));

    t.insert(0);
    t.beginSync();
    t.resolve(0, laneInfo(7));
    t.resolve(1, laneInfo(7));
    t.endSync();

    try testing.expect(!t.isPlaying(0));
    try testing.expect(t.isPlaying(1));
    try testing.expectEqual(playing_uid, fake.lanes[0].uid);
    clock.now = 1_500_000_000;
    t.sync();
    try expectApprox(3, t.beat(1));
}

test "crate index zero is a real lane" {
    var fake = FakeOutput{};
    var clock = TestClock{};
    var t = setup(&fake, &clock);
    defer t.deinit();

    t.beginSync();
    t.resolve(0, laneInfo(0));
    t.endSync();

    t.start(0, .now);
    try testing.expect(t.isPlaying(0));
    try testing.expectEqual(@as(usize, 1), fake.count);
}

/// A lane whose own grid differs from the fixture's, so its rate is not 1.
fn laneInfoAt(id: u64, grid_bpm: f32) LaneInfo {
    var info = laneInfo(id);
    info.grid_bpm = grid_bpm;
    return info;
}

test "every playing lane takes the master rate, scrubbed or not" {
    var fake = FakeOutput{};
    var clock = TestClock{};
    var t = setup(&fake, &clock);
    defer t.deinit();

    t.setTempo(126);
    t.beginSync();
    t.resolve(0, laneInfoAt(1, 120));
    t.resolve(1, laneInfoAt(2, 128));
    t.endSync();
    t.startAll();

    fake.markStarted(1, 0);
    fake.markStarted(2, 0);
    clock.now = 1_000_000;
    t.sync();

    const slow = fake.playingLane(1) orelse return error.NoLane;
    const fast = fake.playingLane(2) orelse return error.NoLane;
    try expectApprox(126.0 / 120.0, slow.tempo);
    try expectApprox(126.0 / 128.0, fast.tempo);

    // The master moves; both lanes are retuned, not just the one touched.
    t.setTempo(132);
    const retuned_slow = fake.playingLane(1) orelse return error.NoLane;
    const retuned_fast = fake.playingLane(2) orelse return error.NoLane;
    try expectApprox(132.0 / 120.0, retuned_slow.tempo);
    try expectApprox(132.0 / 128.0, retuned_fast.tempo);
    try testing.expect(retuned_slow.restart and retuned_fast.restart);

    // Scrubbing a synced lane must not hand the mixer its own tempo.
    t.seek(1, 8);
    const scrubbed = fake.playingLane(2) orelse return error.NoLane;
    try expectApprox(132.0 / 128.0, scrubbed.tempo);

    // Nor may a lane keep the old rate once the master moves again.
    t.setTempo(124);
    const moved = fake.playingLane(2) orelse return error.NoLane;
    try expectApprox(124.0 / 128.0, moved.tempo);
}

test "a lane re-resolved at a new grid takes the new rate at once" {
    var fake = FakeOutput{};
    var clock = TestClock{};
    var t = setup(&fake, &clock);
    defer t.deinit();

    t.beginSync();
    t.resolve(0, laneInfoAt(1, 120));
    t.endSync();
    t.start(0, .now);

    fake.markStarted(1, 0);
    clock.now = 1_000_000;
    t.sync();
    const first = fake.playingLane(1) orelse return error.NoLane;
    try expectApprox(1, first.tempo);

    // The analysis lands while the lane is playing: its grid is now 128, and
    // the master did not move, so nothing else would retune it.
    t.resolve(0, laneInfoAt(1, 128));
    const retuned = fake.playingLane(1) orelse return error.NoLane;
    try expectApprox(120.0 / 128.0, retuned.tempo);

    // The mixer was restarted at the new rate, not merely told about it.
    const entry = fake.findByTrack(1) orelse return error.NoLane;
    try expectApprox(120.0 / 128.0, entry.tempo);
}

test "a joined lane re-resolved at a new grid restarts on a coming bar from its pose" {
    var fake = FakeOutput{};
    var clock = TestClock{};
    var t = setup(&fake, &clock);
    defer t.deinit();

    t.beginSync();
    t.resolve(0, laneInfoAt(1, 120));
    t.resolve(1, laneInfoAt(2, 120));
    t.endSync();
    t.start(0, .now);
    fake.markStarted(1, 0);
    clock.now = 1_000_000_000;
    t.sync();

    t.start(1, .next_bar);
    const bar = (fake.playingLane(2) orelse return error.NoLane).start_at_ns;
    clock.now = bar;
    fake.markStarted(2, bar);
    t.sync();
    const mid_bar_ns = 2_500_000_000;
    clock.now = bar + mid_bar_ns;
    t.sync();

    t.resolve(1, laneInfoAt(2, 128));
    const retuned = fake.playingLane(2) orelse return error.NoLane;
    // Beat 5 of the lane at 120 BPM: the next bar is beat 8, two bars after the join.
    const next_bar_ns = 4_000_000_000;
    const tolerance_ns = 1_000_000;
    const next_bar_s = 4.0;
    const tolerance_s = 0.001;
    try testing.expect(@abs(retuned.start_at_ns - (bar + next_bar_ns)) < tolerance_ns);
    try testing.expectApproxEqAbs(next_bar_s, retuned.start_s, tolerance_s);
    try testing.expect(retuned.rejoin);
    try expectApprox(120.0 / 128.0, retuned.tempo);
}

test "a loop wraps on its bar with the decoder pre-rolled" {
    var fake = FakeOutput{};
    var clock = TestClock{};
    var t = setup(&fake, &clock);
    defer t.deinit();

    t.beginSync();
    t.resolve(0, laneInfo(1));
    t.endSync();
    t.startAll();

    fake.markStarted(1, 0);
    clock.now = 1_000_000;
    t.sync();
    // 120 BPM: two seconds a bar, so beat 8 arrives at four seconds.
    t.setLoop(0, 4, 8);
    const loop = t.loopOf(0) orelse return error.NoLoop;
    try expectApprox(4, loop.begin);
    try expectApprox(8, loop.end);

    // Far from the loop point nothing is scheduled.
    clock.now = 3_000_000_000;
    t.sync();
    const running = fake.playingLane(1) orelse return error.NoLane;
    try testing.expect(!running.restart);

    // Inside the pre-roll the next pass is handed over with a start time on
    // the loop point, and the beat shows where the new pass begins.
    clock.now = 3_900_000_000;
    t.sync();
    const armed = fake.playingLane(1) orelse return error.NoLane;
    try testing.expect(armed.restart);
    try expectApprox(2, @floatCast(armed.start_s));
    try testing.expect(armed.start_at_ns > clock.now);
    // The old pass keeps sounding until the loop end, so the playhead keeps
    // moving towards it rather than jumping back early.
    try expectApprox(7.8, t.beat(0));
    // Beat 7.8 of 8 leaves a fifth of a beat, a tenth of a second at 120.
    const wait: f64 = @as(f64, @floatFromInt(armed.start_at_ns - clock.now)) * 1e-9;
    try testing.expect(@abs(wait - 0.1) < 0.02);

    // The mixer hands the staged pass over at that instant: the beat folds to
    // the loop start and the next pass runs from there.
    fake.markStarted(1, armed.start_at_ns);
    clock.now = armed.start_at_ns;
    t.sync();
    try expectApprox(4, t.beat(0));
    clock.now = armed.start_at_ns + 1_000_000_000;
    t.sync();
    try expectApprox(6, t.beat(0));
}

test "a loop lands on whole beats and never collapses" {
    var fake = FakeOutput{};
    var clock = TestClock{};
    var t = setup(&fake, &clock);
    defer t.deinit();

    t.beginSync();
    t.resolve(0, laneInfo(1));
    t.endSync();
    t.startAll();

    t.setLoop(0, 4.4, 8.6);
    const loop = t.loopOf(0) orelse return error.NoLoop;
    try expectApprox(4, loop.begin);
    try expectApprox(9, loop.end);

    // A thinner ask than a beat would leave nothing to play, so it is refused
    // and the loop stays as it was.
    t.setLoop(0, 8, 8.2);
    const kept = t.loopOf(0) orelse return error.NoLoop;
    try expectApprox(4, kept.begin);
    try expectApprox(9, kept.end);

    // A single beat is a loop.
    t.setLoop(0, 5, 6);
    const beat_loop = t.loopOf(0) orelse return error.NoLoop;
    try expectApprox(5, beat_loop.begin);
    try expectApprox(6, beat_loop.end);
}

test "a loop that is missed folds back instead of running on" {
    var fake = FakeOutput{};
    var clock = TestClock{};
    var t = setup(&fake, &clock);
    defer t.deinit();

    t.beginSync();
    t.resolve(0, laneInfo(1));
    t.endSync();
    t.startAll();

    fake.markStarted(1, 0);
    clock.now = 1_000_000;
    t.sync();
    t.setLoop(0, 4, 8);

    // The clock jumps past the loop end: no pass was scheduled, so it folds.
    clock.now = 5_000_000_000;
    t.sync();
    const folded = fake.playingLane(1) orelse return error.NoLane;
    try testing.expect(folded.restart);
    try testing.expectEqual(clock.now, folded.start_at_ns);
    // Six beats in: two beats past the loop end of eight, folded back.
    try expectApprox(6, t.beat(0));
    try testing.expect(t.isPlaying(0));
}

test "clearing a loop lets the lane run to the end" {
    var fake = FakeOutput{};
    var clock = TestClock{};
    var t = setup(&fake, &clock);
    defer t.deinit();

    t.beginSync();
    t.resolve(0, laneInfo(1));
    t.endSync();
    t.startAll();

    fake.markStarted(1, 0);
    clock.now = 1_000_000;
    t.sync();
    t.setLoop(0, 4, 8);
    t.clearLoop(0);
    try testing.expect(t.loopOf(0) == null);

    // Past the old loop end and past the last beat of a sixteen-beat track.
    clock.now = 9_000_000_000;
    t.sync();
    try testing.expect(!t.isPlaying(0));
}

test "a lone lane takes a tempo change at once" {
    var fake = FakeOutput{};
    var clock = TestClock{};
    var t = setup(&fake, &clock);
    defer t.deinit();

    t.beginSync();
    t.resolve(0, laneInfo(1));
    t.endSync();
    t.start(0, .now);
    fake.markStarted(1, 0);
    clock.now = 1_000_000_000;
    t.sync();

    t.setTempo(126);
    const lane = fake.playingLane(1) orelse return error.NoLane;
    // Nothing to stay in phase with, so no wait for a bar.
    try testing.expectEqual(@as(i128, 0), lane.start_at_ns);
    try testing.expect(lane.restart);
}

test "a staged seek keeps the outgoing playhead until the new audio starts" {
    var fake = FakeOutput{};
    var clock = TestClock{};
    var t = setup(&fake, &clock);
    defer t.deinit();
    t.resolve(0, laneInfo(1));
    t.start(0, .now);
    fake.markStarted(1, 0);
    t.sync();

    clock.now = 500_000_000;
    t.seek(0, 8);
    fake.markStarted(1, 0);
    t.sync();
    try expectApprox(1, t.beat(0));
    clock.now = 1_000_000_000;
    t.sync();
    try expectApprox(2, t.beat(0));

    clock.now = 2_000_000_000;
    fake.markStarted(1, clock.now);
    t.sync();
    try expectApprox(8, t.beat(0));
    clock.now = 2_500_000_000;
    t.sync();
    try expectApprox(9, t.beat(0));
}

test "seeking back to a decoder's original pose still replaces that pass" {
    var fake = FakeOutput{};
    var clock = TestClock{};
    var t = setup(&fake, &clock);
    defer t.deinit();
    t.resolve(0, laneInfo(1));
    t.start(0, .now);
    fake.markStarted(1, 0);
    t.sync();
    clock.now = 500_000_000;
    t.seek(0, 0);
    try testing.expect(fake.playingLane(1).?.restart);
}

test "retuning keeps the old clock until a shared audio handoff" {
    var fake = FakeOutput{};
    var clock = TestClock{};
    var t = setup(&fake, &clock);
    defer t.deinit();
    t.resolve(0, laneInfo(1));
    t.resolve(1, laneInfo(2));
    t.startAll();
    fake.markStarted(1, 0);
    fake.markStarted(2, 0);
    t.sync();
    clock.now = 2_100_000_000;
    t.setTempo(126);
    const handoff = fake.playingLane(1).?.start_at_ns;
    try testing.expect(@abs(handoff - 4_000_000_000) < 1_000);
    fake.markStarted(1, 0);
    fake.markStarted(2, 0);
    clock.now = 2_500_000_000;
    t.sync();
    try expectApprox(5, t.beat(0));
    try expectApprox(5, t.beat(1));
    clock.now = handoff;
    fake.markStarted(1, handoff);
    fake.markStarted(2, handoff);
    t.sync();
    try expectApprox(8, t.beat(0));
    clock.now += 1_000_000_000;
    t.sync();
    try expectApprox(10.1, t.beat(0));
    try expectApprox(10.1, t.beat(1));
}

test "a pending seek is not replaced by the outgoing loop" {
    var fake = FakeOutput{};
    var clock = TestClock{};
    var t = setup(&fake, &clock);
    defer t.deinit();
    t.resolve(0, laneInfo(1));
    t.start(0, .now);
    fake.markStarted(1, 0);
    t.sync();
    t.setLoop(0, 0, 8);
    clock.now = 3_800_000_000;
    t.seek(0, 4);
    clock.now = 3_900_000_000;
    t.sync();
    try expectApprox(2, @floatCast(fake.playingLane(1).?.start_s));
}

test "a missed retune bar carries both lanes to the next shared bar" {
    var fake = FakeOutput{};
    var clock = TestClock{};
    var t = setup(&fake, &clock);
    defer t.deinit();
    t.resolve(0, laneInfo(1));
    t.resolve(1, laneInfo(2));
    t.startAll();
    fake.markStarted(1, 0);
    fake.markStarted(2, 0);
    t.sync();
    clock.now = 500_000_000;
    t.setTempo(126);
    clock.now = 2_200_000_000;
    t.sync();
    const first = fake.playingLane(1).?;
    const second = fake.playingLane(2).?;
    try testing.expectEqual(first.start_at_ns, second.start_at_ns);
    try testing.expect(@abs(first.start_at_ns - 4_000_000_000) < 1_000);
    try expectApprox(4, @floatCast(first.start_s));
    try expectApprox(4.4, t.beat(0));
    try expectApprox(4.4, t.beat(1));
}

test "changing tempo during a seek updates the clock at its handoff" {
    var fake = FakeOutput{};
    var clock = TestClock{};
    var t = setup(&fake, &clock);
    defer t.deinit();
    t.resolve(0, laneInfo(1));
    t.start(0, .now);
    fake.markStarted(1, 0);
    t.sync();
    clock.now = 500_000_000;
    t.seek(0, 8);
    const seek_bar = fake.playingLane(1).?.start_at_ns;
    t.setTempo(126);
    const pass = fake.playingLane(1).?;
    try testing.expectEqual(seek_bar, pass.start_at_ns);
    try testing.expect(@abs(seek_bar - 2_000_000_000) < 1_000);
    try expectApprox(4, @floatCast(pass.start_s));
    fake.markStarted(1, seek_bar);
    clock.now = seek_bar;
    t.sync();
    try expectApprox(8, t.beat(0));
    clock.now = seek_bar + 1_000_000_000;
    t.sync();
    try expectApprox(10.1, t.beat(0));
    try expectApprox(126.0 / 120.0, pass.tempo);
}

test "a retune inside a loop resumes inside the loop" {
    var fake = FakeOutput{};
    var clock = TestClock{};
    var t = setup(&fake, &clock);
    defer t.deinit();
    t.resolve(0, laneInfo(1));
    t.resolve(1, laneInfo(2));
    t.startAll();
    fake.markStarted(1, 0);
    fake.markStarted(2, 0);
    t.sync();
    t.setLoop(0, 4, 8);
    clock.now = 3_500_000_000;
    t.setTempo(126);
    const lane = fake.playingLane(1).?;
    // The shared bar is beat 8, the loop end: the replacement restarts at 4.
    try expectApprox(2, @floatCast(lane.start_s));
}

test "a short loop keeps wrapping at the old tempo until the shared retune bar" {
    var fake = FakeOutput{};
    var clock = TestClock{};
    var t = setup(&fake, &clock);
    defer t.deinit();
    t.resolve(0, laneInfo(1));
    t.resolve(1, laneInfo(2));
    t.startAll();
    fake.markStarted(1, 0);
    fake.markStarted(2, 0);
    t.sync();
    t.setLoop(0, 4, 5);
    clock.now = 2_100_000_000;
    t.setTempo(126);
    try expectApprox(1, fake.playingLane(1).?.tempo);
    const wraps = [_]i128{ 2_500_000_000, 3_000_000_000, 3_500_000_000 };
    for (wraps) |wrap_at| {
        clock.now = wrap_at - 200_000_000;
        t.sync();
        const pass = fake.playingLane(1).?;
        try testing.expect(@abs(pass.start_at_ns - wrap_at) < 1_000);
        try expectApprox(2, @floatCast(pass.start_s));
        try expectApprox(1, pass.tempo);
        fake.markStarted(1, pass.start_at_ns);
        clock.now = wrap_at + 50_000_000;
        t.sync();
        try testing.expect(t.beat(0) < 5);
    }
    const looped = fake.playingLane(1).?;
    const peer = fake.playingLane(2).?;
    try testing.expectEqual(peer.start_at_ns, looped.start_at_ns);
    try testing.expect(@abs(looped.start_at_ns - 4_000_000_000) < 1_000);
    try testing.expect(clock.now < looped.start_at_ns);
    try expectApprox(2, @floatCast(looped.start_s));
    try expectApprox(126.0 / 120.0, looped.tempo);
}

test "a seek on a loop waiting for a retune lands on the shared retune bar" {
    var fake = FakeOutput{};
    var clock = TestClock{};
    var t = setup(&fake, &clock);
    defer t.deinit();
    t.resolve(0, laneInfo(1));
    t.resolve(1, laneInfo(2));
    t.startAll();
    fake.markStarted(1, 0);
    fake.markStarted(2, 0);
    t.sync();
    t.setLoop(0, 4, 5);
    clock.now = 2_100_000_000;
    t.setTempo(126);
    clock.now = 2_700_000_000;
    t.seek(0, 0);
    const seek_pass = fake.playingLane(1).?;
    const peer = fake.playingLane(2).?;
    try testing.expectEqual(peer.start_at_ns, seek_pass.start_at_ns);
    try testing.expect(@abs(seek_pass.start_at_ns - 4_000_000_000) < 1_000);
    try expectApprox(126.0 / 120.0, seek_pass.tempo);
    clock.now = 3_900_000_000;
    t.sync();
    try expectApprox(7.8, t.beat(1));
}

test "a live seek before the first downbeat lands on it" {
    var fake = FakeOutput{};
    var clock = TestClock{};
    var t = setup(&fake, &clock);
    defer t.deinit();
    var info = laneInfo(1);
    info.first_downbeat = 2;
    t.resolve(0, info);
    t.start(0, .now);
    fake.markStarted(1, 0);
    t.sync();
    clock.now = 500_000_000;
    t.seek(0, 0);
    try expectApprox(1, @floatCast(fake.playingLane(1).?.start_s));
}

test "the audible playhead stays on the outgoing pass behind a seek handoff" {
    var fake = FakeOutput{};
    var clock = TestClock{ .audible = 0 };
    var t = setup(&fake, &clock);
    defer t.deinit();
    t.resolve(0, laneInfo(1));
    t.start(0, .now);
    fake.markStarted(1, 0);
    t.sync();
    clock.now = 500_000_000;
    clock.audible = 400_000_000;
    t.seek(0, 8);
    fake.markStarted(1, 2_000_000_000);
    clock.now = 2_050_000_000;
    clock.audible = 1_950_000_000;
    t.sync();
    try expectApprox(3.9, t.beat(0));
    clock.now = 2_200_000_000;
    clock.audible = 2_100_000_000;
    t.sync();
    try expectApprox(8.2, t.beat(0));
}

test "a lane joining a retune follows its shared missed boundary" {
    var fake = FakeOutput{};
    var clock = TestClock{};
    var t = setup(&fake, &clock);
    defer t.deinit();
    for (0..3) |index| t.resolve(index, laneInfo(index + 1));
    _ = t.startGroup(&.{ 0, 1 });
    fake.markStarted(1, 0);
    fake.markStarted(2, 0);
    t.sync();
    clock.now = 500_000_000;
    t.setTempo(126);
    const boundary = fake.playingLane(1).?.start_at_ns;
    clock.now = 600_000_000;
    t.start(2, .now);
    try testing.expectEqual(boundary, fake.playingLane(3).?.start_at_ns);

    clock.now = 2_200_000_000;
    t.sync();
    const retry_at = fake.playingLane(1).?.start_at_ns;
    try testing.expectEqual(retry_at, fake.playingLane(3).?.start_at_ns);
    for (1..4) |track_id| fake.markStarted(track_id, retry_at);
    clock.now = retry_at + 1_000_000_000;
    t.sync();
    try expectApprox(@mod(t.beat(0), 4), t.beat(2));
    try expectApprox(2.1, t.beat(2));
}

test "a new join latches tempo after every outgoing retune lane ends" {
    var fake = FakeOutput{};
    var clock = TestClock{};
    var t = setup(&fake, &clock);
    defer t.deinit();
    for (0..3) |index| t.resolve(index, laneInfo(index + 1));
    _ = t.startGroup(&.{ 0, 1 });
    fake.markStarted(1, 0);
    fake.markStarted(2, 0);
    t.sync();
    clock.now = 500_000_000;
    t.setTempo(126);
    t.start(2, .next_bar);
    const boundary = fake.playingLane(3).?.start_at_ns;
    fake.markEnded(1);
    fake.markEnded(2);
    t.sync();
    fake.markStarted(3, boundary);
    clock.now = boundary + 1_000_000_000;
    t.sync();
    try expectApprox(2.1, t.beat(2));
}
