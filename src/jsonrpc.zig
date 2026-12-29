const std = @import("std");

const types = @import("jsonrpc/types.zig");
const parser = @import("jsonrpc/parser.zig");
const format = @import("jsonrpc/format.zig");
const decode = @import("jsonrpc/decode.zig");

pub const VERSION = types.VERSION;
pub const ErrorCode = types.ErrorCode;
pub const ParseLimits = types.ParseLimits;
pub const ParseError = types.ParseError;
pub const DecodeError = types.DecodeError;
pub const Id = types.Id;
pub const ErrorObject = types.ErrorObject;
pub const Request = types.Request;
pub const Notification = types.Notification;
pub const Response = types.Response;
pub const Message = types.Message;
pub const Parsed = types.Parsed;

pub const readBodyBounded = parser.readBodyBounded;
pub const parseValueBounded = parser.parseValueBounded;
pub const parseValueOwned = parser.parseValueOwned;
pub const parseMessageFromValue = parser.parseMessageFromValue;
pub const parseMessageBounded = parser.parseMessageBounded;
pub const parseMessageOwned = parser.parseMessageOwned;
pub const extractRequestIdForMethod = parser.extractRequestIdForMethod;
pub const isRequestMethod = parser.isRequestMethod;

pub const stringifyAlloc = format.stringifyAlloc;
pub const formatSuccessResponseAlloc = format.formatSuccessResponseAlloc;
pub const formatRawSuccessResponseAlloc = format.formatRawSuccessResponseAlloc;
pub const formatErrorResponseAlloc = format.formatErrorResponseAlloc;
pub const formatRequestAlloc = format.formatRequestAlloc;
pub const formatNotificationAlloc = format.formatNotificationAlloc;

pub const decodeValue = decode.decodeValue;
pub const decodeParams = decode.decodeParams;

test {
    std.testing.refAllDecls(@This());
    std.testing.refAllDecls(types);
    std.testing.refAllDecls(parser);
    std.testing.refAllDecls(format);
    std.testing.refAllDecls(decode);
    _ = @import("jsonrpc/tests.zig");
}
