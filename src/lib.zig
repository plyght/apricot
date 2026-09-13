const std = @import("std");

pub const adapter = @import("adapter.zig");
pub const adapter_conformance = @import("adapter_conformance.zig");
pub const api = @import("api.zig");
pub const carrier = @import("carrier.zig");
pub const carrier_store = @import("carrier_store.zig");
pub const c_api = @import("c_api.zig");
pub const collaboration = @import("collaboration.zig");
pub const conformance = @import("conformance.zig");
pub const edge = @import("edge.zig");
pub const forge_drivers = @import("forge_drivers.zig");
pub const git_facade = @import("git_facade.zig");
pub const filesystem_adapter = @import("filesystem_adapter.zig");
pub const git_forge = @import("git_forge.zig");
pub const git_http = @import("git_http.zig");
pub const git_transport = @import("git_transport.zig");
pub const http_client = @import("http_client.zig");
pub const host = @import("host.zig");
pub const pijul_adapter = @import("pijul_adapter.zig");
pub const pijul_cli = @import("pijul_cli.zig");
pub const pijul_workflow = @import("pijul_workflow.zig");
pub const repository = @import("repository.zig");
pub const sdt_adapter = @import("sdt_adapter.zig");
pub const sdt_codec = @import("sdt_codec.zig");
pub const version = "0.1.0-dev";

test {
    std.testing.refAllDecls(@This());
    _ = @import("integration.zig");
}
