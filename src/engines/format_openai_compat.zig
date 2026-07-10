//! OpenAI-compatible chat-completions formatter — TODO(P2a).
//! Providers: Groq, Cerebras (https://api.cerebras.ai/v1), Gemini
//! (OpenAI-compat endpoint), OpenAI, custom. Small JSON requests fit
//! fx.fetch (64 KiB cap) — use it, with `.response = .stream` for SSE and a
//! one-shot fx timer as the deadline. temperature 0.2, max_tokens 2×input.
//! System prompt: contracts.format_system_prompt.

const std = @import("std");
const contracts = @import("../contracts.zig");

pub const default_base_urls = std.StaticStringMap([]const u8).initComptime(.{
    .{ "groq", "https://api.groq.com/openai/v1" },
    .{ "cerebras", "https://api.cerebras.ai/v1" },
    .{ "gemini", "https://generativelanguage.googleapis.com/v1beta/openai" },
    .{ "openai", "https://api.openai.com/v1" },
});

/// Registry entry point (P2a implements) — one instance serves all
/// OpenAI-compatible chat providers; the concrete one comes from FormatCtx.
pub fn formatter(gpa: std.mem.Allocator, id: contracts.EngineId) ?contracts.Formatter {
    _ = gpa;
    _ = id; // TODO(P2a)
    return null;
}

test {
    std.testing.refAllDecls(@This());
    _ = contracts;
}
