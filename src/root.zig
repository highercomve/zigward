//! zigward: a fast general-purpose allocator that finds memory misuse.
const ward = @import("ward.zig");
pub const Ward = ward.Ward;
pub const Config = ward.Config;
pub const Problem = ward.Problem;
pub const Report = ward.Report;
pub const Stats = ward.Stats;
pub const Leak = ward.Leak;
pub const Sample = @import("sample.zig").Sample;
pub const Pool = @import("pool.zig").Pool;
pub const checkErrorPaths = @import("error_paths.zig").checkErrorPaths;
