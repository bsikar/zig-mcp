pub const jsonrpc = @import("jsonrpc.zig");
pub const protocol = @import("protocol.zig");
pub const schema = @import("schema.zig");
pub const cancel = @import("cancel.zig");
pub const pagination = @import("pagination.zig");
pub const router = @import("router.zig");
pub const server = @import("server.zig");
pub const client = @import("client.zig");

pub const transport = struct {
    pub const stdio = @import("transport/stdio.zig");
    pub const streamable_http = @import("transport/streamable_http.zig");
    pub const memory = @import("transport/memory.zig");
};

pub const PROTOCOL_VERSION = protocol.PROTOCOL_VERSION;
pub const Server = server.Server;
pub const ServerConfig = server.ServerConfig;
pub const Client = client.Client;
pub const Router = router.Router;
pub const RequestContext = router.RequestContext;
pub const BeforeToolCallHook = router.BeforeToolCallHook;
pub const PolicyDecision = router.PolicyDecision;
pub const NotificationSink = router.NotificationSink;
pub const CancelToken = cancel.CancelToken;
pub const ToolResult = protocol.ToolResult;
pub const ContentBlock = protocol.ContentBlock;
pub const ToolAnnotations = protocol.ToolAnnotations;
pub const ResourceContents = protocol.ResourceContents;
pub const StdioTransport = transport.stdio.StdioTransport;
pub const StdioConfig = transport.stdio.StdioConfig;
pub const StreamableHttpServer = transport.streamable_http.StreamableHttpServer;
pub const StreamableHttpConfig = transport.streamable_http.StreamableHttpConfig;
pub const AuthCallback = transport.streamable_http.AuthCallback;
pub const AuthResult = transport.streamable_http.AuthResult;
pub const MemoryTransport = transport.memory.MemoryTransport;

test {
    @import("std").testing.refAllDecls(@This());
    @import("std").testing.refAllDecls(jsonrpc);
    @import("std").testing.refAllDecls(protocol);
    @import("std").testing.refAllDecls(schema);
    @import("std").testing.refAllDecls(cancel);
    @import("std").testing.refAllDecls(pagination);
    @import("std").testing.refAllDecls(router);
    @import("std").testing.refAllDecls(server);
    @import("std").testing.refAllDecls(client);
    @import("std").testing.refAllDecls(transport.stdio);
    @import("std").testing.refAllDecls(transport.streamable_http);
    @import("std").testing.refAllDecls(transport.memory);
}
