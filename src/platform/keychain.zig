//! Keychain-backed credential runtime (P1 shim glue). The SDK never hands app
//! code a `*Runtime`, so this small struct implements the exact duck-typed
//! surface `store/keys.zig`'s `Store(RuntimeT)` expects — setCredential /
//! getCredential / deleteCredential — on top of the shim's flat SecItem entry
//! points (panel_shim.m). The `service` field is honored by construction: the
//! shim hardcodes contracts.keychain_service, which equals `keys.service`.

const std = @import("std");

extern fn shriflow_keychain_set(account: [*]const u8, account_len: usize, secret: [*]const u8, secret_len: usize) c_int;
extern fn shriflow_keychain_get(account: [*]const u8, account_len: usize, out: [*]u8, out_cap: usize) c_long;
extern fn shriflow_keychain_delete(account: [*]const u8, account_len: usize) c_int;

pub const CredentialSpec = struct { service: []const u8, account: []const u8 };
pub const CredentialValue = struct { service: []const u8, account: []const u8, secret: []const u8 };

/// Duck-typed drop-in for native_sdk.Runtime's credential surface.
pub const Runtime = struct {
    pub fn setCredential(_: *Runtime, v: CredentialValue) !void {
        if (shriflow_keychain_set(v.account.ptr, v.account.len, v.secret.ptr, v.secret.len) != 0)
            return error.KeychainSetFailed;
    }

    /// Reads the secret into `out`, returning the filled slice, or null when
    /// the item doesn't exist. Any other failure is an error.
    pub fn getCredential(_: *Runtime, spec: CredentialSpec, out: []u8) !?[]const u8 {
        const n = shriflow_keychain_get(spec.account.ptr, spec.account.len, out.ptr, out.len);
        if (n == -1) return null; // errSecItemNotFound
        if (n < 0) return error.KeychainGetFailed;
        return out[0..@intCast(n)];
    }

    pub fn deleteCredential(_: *Runtime, spec: CredentialSpec) !void {
        if (shriflow_keychain_delete(spec.account.ptr, spec.account.len) != 0)
            return error.KeychainDeleteFailed;
    }
};
