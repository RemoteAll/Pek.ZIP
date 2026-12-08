//! `Config/Ip.toml`：平台地址、数据目录、下载开关。
//!
//! 与 Rust `Pek.IP::config` 同口径（默认平台 `https://p.sc8.fun`，只改一行即可换平台）：
//!
//! ```toml
//! # RPanelServer 平台地址（固定，一般不改）
//! StoreUrl = "https://p.sc8.fun"
//! # 平台 Ed25519 公钥；非空 = 强制校验组件目录签名
//! PubKey = ""
//! # 本地数据目录 / 下载缓存 / 客户端状态
//! DataDir = "data"
//! CacheDir = "Data/IpCache"
//! StateDir = "Data/IpClient"
//! # 启动时是否允许自动注册/申请票据（v0.1 未接授权流程，预留）
//! AutoEnroll = true
//! # 是否下载 IPv6 xdb（约 37 MiB）
//! DownloadV6 = false
//! # 平台 https 自定义根证书（PEM，内网/自签平台）
//! # CaFile = "Config/ca.pem"
//! ```
//!
//! 解析器只支持「顶层 `Key = value`」这一子集（与模板一一对应，够用且无依赖）；
//! 相对路径一律按 `base` 解析，**`base` 默认是程序所在目录**（以前是当前目录）。
//! 这一条很关键：客户端身份 `StateDir/install.id` 就落在这里，按 cwd 解析时换个目录启动
//! 就会生成新身份 —— 平台「IP 授权」页同一台机器多条授权、配额还被成倍放大。

const std = @import("std");
const fsutil = @import("fsutil.zig");

/// 默认 RPanelServer 平台地址（固定；一般无需修改）。
pub const DEFAULT_STORE_URL = "https://p.sc8.fun";

/// 默认自动探测的镜像地址（本机 RAgent 的 `/ipdb`，端口与其 `LocalPort` 默认值一致）。
pub const DEFAULT_MIRROR_PROBE_URL = "http://127.0.0.1:5501/ipdb";

/// 内置配置模板（首次运行自动落盘）。
pub const TEMPLATE =
    \\# Pek.ZIP 配置（首次运行自动生成；只改需要的那几行）
    \\# RPanelServer 平台地址（固定，一般不改）
    \\StoreUrl = "https://p.sc8.fun"
    \\# 平台 Ed25519 公钥：64 位 hex（32 字节裸公钥）或 88 位 hex（44 字节 SPKI DER）。
    \\# 留空 = 首次注册时从平台响应里学习公钥并落盘固定（TOFU），**不需要每个应用都配**；
    \\# 只有要“预置强校验”（不允许首次学习）时才填。
    \\PubKey = ""
    \\# 本地数据目录（xdb / mmdb 放这里）
    \\DataDir = "data"
    \\# 下载缓存目录（解压后的版本目录 + 缓存标记）
    \\CacheDir = "Data/IpCache"
    \\# 客户端状态目录（installId / 私钥 / License；相对路径按**程序所在目录**解析）
    \\# 不要把这里指向临时目录：每换一个目录就是一个新身份，平台会出现重复授权。
    \\StateDir = "Data/IpClient"
    \\# 启动时是否自动注册/申请票据
    \\AutoEnroll = true
    \\# 是否下载 IPv6 xdb（约 37 MiB）
    \\DownloadV6 = false
    \\# 组件目录缓存新鲜期（秒）：期间只读本地 catalog，不联网（0 = 每次都拉）
    \\CatalogMaxAge = 3600
    \\# 单次 HTTP 请求总超时（毫秒；0 = 不限）。平台不可达时 sync 不会无限挂住；
    \\# 下载大包可用更长预算（比如 600000）。
    \\HttpTimeoutMs = 120000
    \\# 后台定时检查更新的间隔（分钟；0 = 关闭）。开启后每轮只多一次目录 GET，
    \\# 且受 CatalogMaxAge 约束——只在发现新版本时才下包（常驻服务推荐 360）。
    \\AutoUpdateMinutes = 0
    \\# 本地镜像（可选）：指向本机/内网的组件镜像（如 RAgent 的 /ipdb），
    \\# 配了之后目录与安装包都从镜像拿（目录签名仍用平台公钥校，镜像只转发不重签）。
    \\# 好处：同一台机器的多个进程只让镜像下一次；镜像未就绪时自动回落平台。
    \\# MirrorUrl = "http://127.0.0.1:8899/ipdb"
    \\# 自动发现：MirrorUrl 留空时探测这个地址（默认本机 RAgent 5501/ipdb，返回 2xx 就用）；
    \\# 设为空串 = 关闭自动探测；探测超时 800ms，且只在真要联网时探一次。
    \\MirrorProbeUrl = "http://127.0.0.1:5501/ipdb"
    \\# —— 多应用 / 多节点共享（推荐）——
    \\# 同一台机器上的所有应用指向同一组目录：一次注册（StateDir）、一次下载（CacheDir），
    \\# 其余进程直接复用；并发启动由 CacheDir/.sync.lock 保证只有一个去下载。
    \\# DataDir  = "C:/ProgramData/Pek.ZIP/data"
    \\# CacheDir = "C:/ProgramData/Pek.ZIP/cache"
    \\# StateDir = "C:/ProgramData/Pek.ZIP/client"
    \\# 平台 https 自定义根证书（PEM 文件；内网/自签平台用）
    \\# CaFile = "Config/ca.pem"
    \\
;

pub const Error = error{
    ConfigDirCreateFailed,
    TemplateWriteFailed,
    ConfigReadFailed,
    ConfigTooLarge,
    ConfigParseFailed,
    OutOfMemory,
};

/// 运行配置。
pub const Config = struct {
    gpa: std.mem.Allocator,
    /// 解析基准目录（相对路径都按它拼）。
    base: []u8,
    store_url: []u8,
    pubkey: []u8,
    /// 本地镜像根（如 `http://127.0.0.1:8899/ipdb`；空 = 尝试自动探测）。
    mirror_url: []u8,
    /// 自动探测地址（默认本机 RAgent `http://127.0.0.1:5501/ipdb`；空串 = 关闭探测）。
    mirror_probe_url: []u8,
    data_dir: []u8,
    cache_dir: []u8,
    state_dir: []u8,
    auto_enroll: bool = true,
    download_v6: bool = false,
    /// 组件目录缓存新鲜期（秒）：期间只读本地 catalog，不联网。0 = 每次都拉。
    catalog_max_age: u32 = 3600,
    /// 单次 HTTP 请求总超时（毫秒；0 = 不限）。见 `http.zig` 顶部关于 std 源码的说明。
    http_timeout_ms: u32 = 120_000,
    /// 后台定时检查更新的间隔（分钟；0 = 关闭）。开启后每轮只多一次目录 GET，有新版本才下包。
    auto_update_minutes: u32 = 0,
    ca_file: ?[]u8 = null,

    pub fn deinit(self: *Config) void {
        const gpa = self.gpa;
        gpa.free(self.base);
        gpa.free(self.store_url);
        gpa.free(self.pubkey);
        gpa.free(self.mirror_url);
        gpa.free(self.mirror_probe_url);
        gpa.free(self.data_dir);
        gpa.free(self.cache_dir);
        gpa.free(self.state_dir);
        if (self.ca_file) |p| gpa.free(p);
        self.* = undefined;
    }

    /// 读取 `{base}/Config/Ip.toml`；不存在时按内置模板生成。
    pub fn load(io: std.Io, gpa: std.mem.Allocator, base: []const u8) Error!Config {
        var cfg = Config{
            .gpa = gpa,
            .base = gpa.dupe(u8, base) catch return Error.OutOfMemory,
            .store_url = gpa.dupe(u8, DEFAULT_STORE_URL) catch return Error.OutOfMemory,
            .pubkey = gpa.dupe(u8, "") catch return Error.OutOfMemory,
            .mirror_url = gpa.dupe(u8, "") catch return Error.OutOfMemory,
            .mirror_probe_url = gpa.dupe(u8, DEFAULT_MIRROR_PROBE_URL) catch return Error.OutOfMemory,
            .data_dir = undefined,
            .cache_dir = undefined,
            .state_dir = undefined,
        };
        errdefer cfg.deinit();

        cfg.data_dir = try cfg.resolve("data");
        cfg.cache_dir = try cfg.resolve("Data/IpCache");
        cfg.state_dir = try cfg.resolve("Data/IpClient");

        const rel = std.fs.path.join(gpa, &.{ "Config", "Ip.toml" }) catch return Error.OutOfMemory;
        defer gpa.free(rel);
        const path = std.fs.path.join(gpa, &.{ base, rel }) catch return Error.OutOfMemory;
        defer gpa.free(path);

        std.Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(path) orelse "Config") catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => return Error.ConfigDirCreateFailed,
        };

        const text = readOrCreate(io, gpa, path) catch |err| switch (err) {
            error.FileNotFound => return Error.ConfigReadFailed,
            error.StreamTooLong => return Error.ConfigTooLarge,
            else => return Error.ConfigReadFailed,
        };
        defer gpa.free(text);

        try cfg.applyToml(text);
        return cfg;
    }

    /// 解析 TOML 子集（顶层 `Key = value`）。
    fn applyToml(self: *Config, text: []const u8) Error!void {
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |raw_line| {
            const line = std.mem.trim(u8, raw_line, " \t\r");
            if (line.len == 0 or line[0] == '#') continue;
            if (line[0] == '[') continue; // 不支持的 section 直接跳过
            const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
            const key = std.mem.trim(u8, line[0..eq], " \t");
            const value = std.mem.trim(u8, line[eq + 1 ..], " \t");

            if (std.mem.eql(u8, key, "StoreUrl")) {
                const text_value = unquote(value);
                if (text_value.len > 0) try self.setStoreUrl(text_value);
            } else if (std.mem.eql(u8, key, "PubKey")) {
                try self.setPubKey(unquote(value));
            } else if (std.mem.eql(u8, key, "MirrorUrl")) {
                try self.setMirrorUrl(unquote(value));
            } else if (std.mem.eql(u8, key, "MirrorProbeUrl")) {
                try self.setProbeUrl(unquote(value));
            } else if (std.mem.eql(u8, key, "DataDir")) {
                const path = unquote(value);
                if (path.len > 0) try self.setPath(&self.data_dir, path);
            } else if (std.mem.eql(u8, key, "CacheDir")) {
                const path = unquote(value);
                if (path.len > 0) try self.setPath(&self.cache_dir, path);
            } else if (std.mem.eql(u8, key, "StateDir")) {
                const path = unquote(value);
                if (path.len > 0) try self.setPath(&self.state_dir, path);
            } else if (std.mem.eql(u8, key, "AutoEnroll")) {
                self.auto_enroll = parseBool(value) orelse self.auto_enroll;
            } else if (std.mem.eql(u8, key, "DownloadV6")) {
                self.download_v6 = parseBool(value) orelse self.download_v6;
            } else if (std.mem.eql(u8, key, "CatalogMaxAge")) {
                self.catalog_max_age = std.fmt.parseInt(u32, unquote(value), 10) catch self.catalog_max_age;
            } else if (std.mem.eql(u8, key, "HttpTimeoutMs")) {
                self.http_timeout_ms = std.fmt.parseInt(u32, unquote(value), 10) catch self.http_timeout_ms;
            } else if (std.mem.eql(u8, key, "AutoUpdateMinutes")) {
                self.auto_update_minutes = std.fmt.parseInt(u32, unquote(value), 10) catch self.auto_update_minutes;
            } else if (std.mem.eql(u8, key, "CaFile")) {
                const path = unquote(value);
                if (path.len > 0) {
                    const resolved = try self.resolve(path);
                    if (self.ca_file) |old| self.gpa.free(old);
                    self.ca_file = resolved;
                }
            }
        }
    }

    /// 相对路径按 base 解析为绝对/带前缀路径（新分配，替换目标字段）。
    fn setPath(self: *Config, field: *[]u8, value: []const u8) Error!void {
        const resolved = try self.resolve(value);
        self.gpa.free(field.*);
        field.* = resolved;
    }

    fn setStoreUrl(self: *Config, value: []const u8) Error!void {
        var trimmed = value;
        while (trimmed.len > 0 and trimmed[trimmed.len - 1] == '/') trimmed = trimmed[0 .. trimmed.len - 1];
        const dup = self.gpa.dupe(u8, trimmed) catch return Error.OutOfMemory;
        self.gpa.free(self.store_url);
        self.store_url = dup;
    }

    fn setPubKey(self: *Config, value: []const u8) Error!void {
        const dup = self.gpa.dupe(u8, value) catch return Error.OutOfMemory;
        self.gpa.free(self.pubkey);
        self.pubkey = dup;
    }

    /// 镜像地址去掉尾部 `/`（空串 = 自动探测）。
    fn setMirrorUrl(self: *Config, value: []const u8) Error!void {
        var trimmed = value;
        while (trimmed.len > 0 and trimmed[trimmed.len - 1] == '/') trimmed = trimmed[0 .. trimmed.len - 1];
        const dup = self.gpa.dupe(u8, trimmed) catch return Error.OutOfMemory;
        self.gpa.free(self.mirror_url);
        self.mirror_url = dup;
    }

    /// 探测地址同样去尾部 `/`；**显式空串 = 关闭探测**（与“没写这行”不同：没写保持默认）。
    fn setProbeUrl(self: *Config, value: []const u8) Error!void {
        var trimmed = value;
        while (trimmed.len > 0 and trimmed[trimmed.len - 1] == '/') trimmed = trimmed[0 .. trimmed.len - 1];
        const dup = self.gpa.dupe(u8, trimmed) catch return Error.OutOfMemory;
        self.gpa.free(self.mirror_probe_url);
        self.mirror_probe_url = dup;
    }

    fn resolve(self: *Config, value: []const u8) Error![]u8 {
        if (std.fs.path.isAbsolute(value)) {
            return self.gpa.dupe(u8, value) catch return Error.OutOfMemory;
        }
        return std.fs.path.join(self.gpa, &.{ self.base, value }) catch return Error.OutOfMemory;
    }
};

fn unquote(value: []const u8) []const u8 {
    if (value.len >= 2 and value[0] == '"' and value[value.len - 1] == '"') {
        return value[1 .. value.len - 1];
    }
    if (value.len >= 2 and value[0] == '\'' and value[value.len - 1] == '\'') {
        return value[1 .. value.len - 1];
    }
    return value;
}

fn parseBool(value: []const u8) ?bool {
    if (std.ascii.eqlIgnoreCase(value, "true") or std.mem.eql(u8, value, "1")) return true;
    if (std.ascii.eqlIgnoreCase(value, "false") or std.mem.eql(u8, value, "0")) return false;
    return null;
}

/// 读配置文件；不存在时写模板再读。
fn readOrCreate(io: std.Io, gpa: std.mem.Allocator, path: []const u8) ![]u8 {
    if (std.Io.Dir.cwd().openFile(io, path, .{})) |file| {
        defer file.close(io);
        const stat = try file.stat(io);
        if (stat.size > 1024 * 1024) return error.StreamTooLong;
        var buffer: [16 * 1024]u8 = undefined;
        var reader = file.reader(io, &buffer);
        return reader.interface.allocRemaining(gpa, .limited(1024 * 1024));
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    }

    // 首次运行：写模板（原子写，避免断电留下半截配置）
    try fsutil.writeFileAtomic(io, gpa, path, TEMPLATE);
    return gpa.dupe(u8, TEMPLATE);
}

// ---------------------------------------------------------------------------
// 测试
// ---------------------------------------------------------------------------

const testing = std.testing;

test "首次运行生成模板并解析默认值" {
    const gpa = testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const base = "G:/Code/Zig/Pek.ZIP/.zig-cache/cfgtest";
    std.Io.Dir.cwd().deleteTree(io, base) catch {};

    var cfg = try Config.load(io, gpa, base);
    defer cfg.deinit();
    try testing.expectEqualStrings(DEFAULT_STORE_URL, cfg.store_url);
    try testing.expectEqualStrings("", cfg.pubkey);
    try testing.expect(cfg.auto_enroll);
    try testing.expect(!cfg.download_v6);
    try testing.expect(std.mem.endsWith(u8, cfg.data_dir, "data"));
    try testing.expect(std.mem.endsWith(u8, cfg.cache_dir, "IpCache"));

    // 二次加载（已存在）必须幂等
    var cfg2 = try Config.load(io, gpa, base);
    defer cfg2.deinit();
    try testing.expectEqualStrings(cfg.store_url, cfg2.store_url);

    std.Io.Dir.cwd().deleteTree(io, base) catch {};
}

test "TOML 覆盖与路径解析" {
    const gpa = testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const base = "G:/Code/Zig/Pek.ZIP/.zig-cache/cfgtest2";
    std.Io.Dir.cwd().deleteTree(io, base) catch {};
    try std.Io.Dir.cwd().createDirPath(io, base);
    const path = base ++ "/Config/Ip.toml";
    try std.Io.Dir.cwd().createDirPath(io, base ++ "/Config");
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = path,
        .data =
        \\StoreUrl = "http://127.0.0.1:5502/"
        \\PubKey = "abc"
        \\DataDir = "mydata"
        \\DownloadV6 = true
        \\AutoEnroll = false
        \\
        ,
    });

    var cfg = try Config.load(io, gpa, base);
    defer cfg.deinit();
    try testing.expectEqualStrings("http://127.0.0.1:5502", cfg.store_url);
    try testing.expectEqualStrings("abc", cfg.pubkey);
    try testing.expect(cfg.download_v6);
    try testing.expect(!cfg.auto_enroll);
    try testing.expect(std.mem.endsWith(u8, cfg.data_dir, "mydata"));

    std.Io.Dir.cwd().deleteTree(io, base) catch {};
}
