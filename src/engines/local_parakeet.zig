//! sherpa-onnx C API binding for the local Parakeet TDT 0.6B v2 model.
//!
//! The recognizer is kept warm once a model is selected. Decoding runs on a
//! detached worker and posts its terminal event through the normal SttSink,
//! precisely matching the existing whisper.cpp lifecycle.

const std = @import("std");
const contracts = @import("../contracts.zig");
const models = @import("models.zig");

const c = @cImport({
    @cInclude("sherpa-onnx/c-api/c-api.h");
});

const Io = std.Io;
const Buf = contracts.Buf;
const SttOpts = contracts.SttOpts;
const SttSink = contracts.SttSink;
const EngineError = contracts.EngineError;

export fn shriflow_parakeet_stt_present() usize {
    return @intFromPtr(&c.SherpaOnnxGetVersionStr);
}

fn nThreads() c_int {
    const n = std.Thread.getCpuCount() catch 4;
    return @intCast(std.math.clamp(n, 1, 8));
}

pub const ParakeetEngine = struct {
    gpa: std.mem.Allocator,
    mutex: Io.Mutex = .init,
    recognizer: ?*const c.SherpaOnnxOfflineRecognizer = null,
    loaded_model: Buf(64) = .{},
    models_dir: []const u8,

    fn unload(self: *ParakeetEngine, io: Io) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.recognizer) |recognizer| c.SherpaOnnxDestroyOfflineRecognizer(recognizer);
        self.recognizer = null;
        self.loaded_model = .{};
    }

    fn ensureLoaded(self: *ParakeetEngine, io: Io, model_id: []const u8) !*const c.SherpaOnnxOfflineRecognizer {
        if (!std.mem.eql(u8, model_id, models.parakeet_id)) return error.UnsupportedModel;
        if (self.recognizer != null and self.loaded_model.eql(model_id)) return self.recognizer.?;
        if (self.recognizer) |old| c.SherpaOnnxDestroyOfflineRecognizer(old);
        self.recognizer = null;

        const root = try models.parakeetDirPath(self.gpa, self.models_dir);
        defer self.gpa.free(root);
        const encoder = try std.fs.path.join(self.gpa, &.{ root, "encoder.int8.onnx" });
        defer self.gpa.free(encoder);
        const decoder = try std.fs.path.join(self.gpa, &.{ root, "decoder.int8.onnx" });
        defer self.gpa.free(decoder);
        const joiner = try std.fs.path.join(self.gpa, &.{ root, "joiner.int8.onnx" });
        defer self.gpa.free(joiner);
        const tokens = try std.fs.path.join(self.gpa, &.{ root, "tokens.txt" });
        defer self.gpa.free(tokens);
        inline for (.{ encoder, decoder, joiner, tokens }) |path| {
            Io.Dir.cwd().access(io, path, .{}) catch return error.ModelMissing;
        }
        const encoder_z = try self.gpa.dupeZ(u8, encoder);
        defer self.gpa.free(encoder_z);
        const decoder_z = try self.gpa.dupeZ(u8, decoder);
        defer self.gpa.free(decoder_z);
        const joiner_z = try self.gpa.dupeZ(u8, joiner);
        defer self.gpa.free(joiner_z);
        const tokens_z = try self.gpa.dupeZ(u8, tokens);
        defer self.gpa.free(tokens_z);

        var config: c.SherpaOnnxOfflineRecognizerConfig = std.mem.zeroes(c.SherpaOnnxOfflineRecognizerConfig);
        config.feat_config.sample_rate = @intCast(contracts.sample_rate_hz);
        config.feat_config.feature_dim = 80;
        config.model_config.transducer.encoder = encoder_z.ptr;
        config.model_config.transducer.decoder = decoder_z.ptr;
        config.model_config.transducer.joiner = joiner_z.ptr;
        config.model_config.tokens = tokens_z.ptr;
        config.model_config.provider = "cpu";
        config.model_config.model_type = "nemo_transducer";
        config.model_config.num_threads = nThreads();
        config.decoding_method = "greedy_search";
        config.max_active_paths = 1;

        const recognizer = c.SherpaOnnxCreateOfflineRecognizer(&config) orelse return error.LoadFailed;
        self.recognizer = recognizer;
        self.loaded_model.set(model_id);
        return recognizer;
    }

    fn transcribeSpan(self: *ParakeetEngine, io: Io, a: std.mem.Allocator, opts: *const SttOpts, samples: []const i16) !?[]u8 {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const recognizer = try self.ensureLoaded(io, opts.model.slice());
        const pcm = try a.alloc(f32, samples.len);
        defer a.free(pcm);
        for (samples, pcm) |sample, *out| out.* = @as(f32, @floatFromInt(sample)) / 32768.0;

        const stream = c.SherpaOnnxCreateOfflineStream(recognizer) orelse return error.DecodeFailed;
        defer c.SherpaOnnxDestroyOfflineStream(stream);
        c.SherpaOnnxAcceptWaveformOffline(stream, @intCast(contracts.sample_rate_hz), pcm.ptr, @intCast(pcm.len));
        c.SherpaOnnxDecodeOfflineStream(recognizer, stream);
        const result = c.SherpaOnnxGetOfflineStreamResult(stream) orelse return error.DecodeFailed;
        defer c.SherpaOnnxDestroyOfflineRecognizerResult(result);
        if (result.*.text == null) return null;
        const text = std.mem.trim(u8, std.mem.span(result.*.text), " \t\r\n");
        if (text.len == 0) return null;
        return try a.dupe(u8, text);
    }
};

var g_engine: ParakeetEngine = undefined;
var g_engine_ready = false;
var g_models_dir_buf: [1024]u8 = undefined;

pub fn engine(gpa: std.mem.Allocator) ?contracts.SttEngine {
    if (!g_engine_ready) {
        const support = models.defaultAppSupportDir(gpa) catch return null;
        defer gpa.free(support);
        const dir = models.modelsDir(gpa, support) catch return null;
        defer gpa.free(dir);
        if (dir.len > g_models_dir_buf.len) return null;
        @memcpy(g_models_dir_buf[0..dir.len], dir);
        g_engine = .{ .gpa = gpa, .models_dir = g_models_dir_buf[0..dir.len] };
        g_engine_ready = true;
    }
    return .{ .ctx = &g_engine, .transcribe_fn = transcribeFn };
}

pub fn evictIfLoaded(model_id: []const u8) void {
    if (!g_engine_ready or !g_engine.loaded_model.eql(model_id)) return;
    var threaded: Io.Threaded = .init(g_engine.gpa, .{});
    defer threaded.deinit();
    g_engine.unload(threaded.io());
}

fn fromCtx(ctx: *anyopaque) *ParakeetEngine {
    return @ptrCast(@alignCast(ctx));
}

const BatchJob = struct {
    engine: *ParakeetEngine,
    samples: []i16,
    opts: SttOpts,
    sink: SttSink,
};

fn transcribeFn(ctx: *anyopaque, samples: []const i16, opts: SttOpts, sink: SttSink) void {
    const self = fromCtx(ctx);
    const copy = self.gpa.dupe(i16, samples) catch {
        sink.post(.{ .err = err(.internal, "oom") });
        return;
    };
    const job = self.gpa.create(BatchJob) catch {
        self.gpa.free(copy);
        sink.post(.{ .err = err(.internal, "oom") });
        return;
    };
    job.* = .{ .engine = self, .samples = copy, .opts = opts, .sink = sink };
    const thread = std.Thread.spawn(.{}, batchWorker, .{job}) catch {
        self.gpa.free(copy);
        self.gpa.destroy(job);
        sink.post(.{ .err = err(.internal, "spawn failed") });
        return;
    };
    thread.detach();
}

fn batchWorker(job: *BatchJob) void {
    defer {
        job.engine.gpa.free(job.samples);
        job.engine.gpa.destroy(job);
    }
    var threaded: Io.Threaded = .init(job.engine.gpa, .{});
    defer threaded.deinit();
    const text = job.engine.transcribeSpan(threaded.io(), job.engine.gpa, &job.opts, job.samples) catch |e| {
        job.sink.post(.{ .err = errFor(e) });
        return;
    } orelse (job.engine.gpa.dupe(u8, "") catch {
        job.sink.post(.{ .err = err(.internal, "oom") });
        return;
    });
    defer job.engine.gpa.free(text);
    const owned = contracts.event_alloc.dupe(u8, text) catch {
        job.sink.post(.{ .err = err(.internal, "oom") });
        return;
    };
    const duration_ms: u32 = @intCast((job.samples.len * 1000) / contracts.sample_rate_hz);
    job.sink.post(.{ .done = .{ .text = owned, .duration_ms = duration_ms, .engine = .parakeet } });
}

fn err(kind: contracts.EngineErrorKind, detail: []const u8) EngineError {
    return .{ .kind = kind, .engine = .parakeet, .detail = Buf(160).init(detail) };
}

fn errFor(e: anyerror) EngineError {
    return switch (e) {
        error.ModelMissing => err(.model_missing, "model not downloaded"),
        error.UnsupportedModel => err(.bad_request, "unsupported Parakeet model"),
        error.LoadFailed => err(.internal, "Parakeet model load failed"),
        error.DecodeFailed => err(.internal, "Parakeet decode failed"),
        error.OutOfMemory => err(.internal, "oom"),
        else => err(.internal, @errorName(e)),
    };
}

test "sherpa-onnx links and reports a version" {
    const version = c.SherpaOnnxGetVersionStr();
    try std.testing.expect(version != null);
    try std.testing.expect(std.mem.span(version).len > 0);
    _ = shriflow_parakeet_stt_present();
}
