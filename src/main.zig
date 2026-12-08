//! `zpk` —— Pek.ZIP 命令行工具。
//!
//! ```text
//! zpk lookup  <ip>...   查询归属地（本地数据；同时后台补缺，便于观察启动异步行为）
//! zpk sync              阻塞式补齐数据（从 StoreUrl 下载缺失数据集）
//! zpk selfcheck         打印配置、数据集状态与样例查询（排障用）
//! zpk version           版本信息
//!
//! 公共参数：`--base <目录>`（默认 **程序所在目录**，配置在 `<目录>/Config/Ip.toml`）
//!
//! 为什么默认程序目录而不是当前目录：客户端身份（`install.id` / `client.key`）落在
//! `<基目录>/Data/IpClient`，按 cwd 解析时换个目录启动就会生成新身份 → 平台「IP 授权」页
//! 同一台机器出现多条授权（配额也按身份算，成倍放大）。
//! ```

const std = @import("std");
const pek = @import("pek_zip");

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);

    const code = run(io, gpa, args) catch |err| {
        var buf: [256]u8 = undefined;
        const text = std.fmt.bufPrint(&buf, "zpk: 失败：{s}\n", .{@errorName(err)}) catch "zpk: 失败\n";
        try std.Io.File.stderr().writeStreamingAll(io, text);
        return std.process.exit(2);
    };
    if (code != 0) std.process.exit(code);
}

fn run(io: std.Io, gpa: std.mem.Allocator, argv: []const [:0]const u8) !u8 {
    // 默认基目录 = 程序所在目录（取不到才退当前目录）；显式 `--base` 优先。
    // 这样同一台机器只有一套 `Data/IpClient` 身份，不会因为从不同目录启动而重复注册。
    var base_owned: ?[]u8 = null;
    defer if (base_owned) |text| gpa.free(text);
    var base: []const u8 = blk: {
        if (pek.fsutil.exeDirAlloc(io, gpa)) |dir| {
            base_owned = dir;
            break :blk dir;
        }
        break :blk ".";
    };
    var online = false;
    var force_refresh = false;
    var fast = false;
    var positional: [64][]const u8 = undefined;
    var positional_count: usize = 0;

    var i: usize = 1;
    while (i < argv.len) : (i += 1) {
        const arg = argv[i];
        if (std.mem.eql(u8, arg, "--base")) {
            i += 1;
            if (i >= argv.len) return usage(io, "缺少 --base 的目录参数");
            base = argv[i];
            continue;
        }
        if (std.mem.startsWith(u8, arg, "--base=")) {
            base = arg["--base=".len..];
            continue;
        }
        if (std.mem.eql(u8, arg, "--online")) {
            online = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--force")) {
            force_refresh = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--fast")) {
            fast = true;
            continue;
        }
        if (std.mem.startsWith(u8, arg, "-")) return usage(io, "未知参数");
        if (positional_count >= positional.len) return usage(io, "参数过多");
        positional[positional_count] = arg;
        positional_count += 1;
    }

    if (positional_count == 0) return usage(io, "缺少子命令");
    const command = positional[0];

    if (std.mem.eql(u8, command, "version")) {
        try stdout(io, "zpk " ++ VERSION ++ "（Pek.ZIP）\n");
        return 0;
    }

    if (std.mem.eql(u8, command, "lookup")) {
        if (positional_count < 2) return usage(io, "lookup 需要至少一个 IP");
        // 默认只读本地（不因网络卡住）；`--online` 才启用「后台补缺 + 等下载结束」
        const manager = try pek.Manager.start(io, gpa, base, .{
            .background = online,
            .allow_partial = true,
            .skip_world_for_china = fast,
        });
        defer manager.destroy();

        var scratch: pek.Scratch = .{};
        var buf: [128]u8 = undefined;
        var line: [512]u8 = undefined;
        for (positional[1..positional_count]) |text| {
            const location = manager.lookupStr(&scratch, text) catch |err| {
                const msg = try std.fmt.bufPrint(&line, "{s}\t查询失败：{s}\n", .{ text, @errorName(err) });
                try stdout(io, msg);
                continue;
            };
            var ip_buf: [46]u8 = undefined;
            const short = location.displayShort(&buf);
            const class_text = if (location.ip_class) |class| class.label() else "";
            const msg = try std.fmt.bufPrint(&line, "{s}\t{s}\t{s}\t{s}\n", .{
                location.ip.toString(&ip_buf),
                short,
                location.source.label(),
                // 保留地址的「国家」本身就是分类标签，不重复打印
                if (std.mem.eql(u8, class_text, short)) "" else class_text,
            });
            try stdout(io, msg);
        }

        // `--online`：等后台补数据结束再退出（既看到"立即可用"，又能确认下载结果）
        manager.waitIdle();
        if (manager.lastError().len > 0) {
            const msg = try std.fmt.bufPrint(&line, "后台数据任务：{s}\n", .{manager.lastError()});
            try stderr(io, msg);
            return 1;
        }
        return 0;
    }

    if (std.mem.eql(u8, command, "csv2db")) {
        // DB-IP CSV → 纯真 QQWry（仅适合 country/asn 级或裁剪后的数据；超 16 MiB 会明确报错）
        if (positional_count < 3) return usage(io, "csv2db 需要 <输入.csv> <输出.dat>");
        const stats = pek.qqwry_writer.convert(io, gpa, positional[1], positional[2]) catch |err| {
            var buf: [512]u8 = undefined;
            const hint = if (err == error.TooLarge) "（纯真格式偏移只有 24 位，数据区须 < 16 MiB：请用 country 级 CSV 或先按国家裁剪）" else "";
            try stderr(io, try std.fmt.bufPrint(&buf, "csv2db 失败：{s}{s}\n", .{ @errorName(err), hint }));
            return 1;
        };
        var line: [512]u8 = undefined;
        try stdout(io, try std.fmt.bufPrint(&line, "转换完成：{d} 条（跳过 {d}），数据区 {d} 字节，文件 {d} 字节\n", .{
            stats.records, stats.skipped, stats.data_bytes, stats.output_bytes,
        }));
        return 0;
    }

    if (std.mem.eql(u8, command, "online")) {
        if (positional_count < 2) return usage(io, "online 需要至少一个 IP");
        var client = try pek.http.Client.init(io, gpa, null);
        defer client.deinit();
        const resolver = pek.online.Resolver{ .gpa = gpa };
        var line: [512]u8 = undefined;
        for (positional[1..positional_count]) |text| {
            if (resolver.lookup(&client, text)) |record| {
                var buf: [256]u8 = undefined;
                defer record.deinit(gpa);
                try stdout(io, try std.fmt.bufPrint(&line, "{s}\t{s}\n", .{ text, record.display(&buf) }));
            } else {
                try stdout(io, try std.fmt.bufPrint(&line, "{s}\t（在线查询失败或未命中）\n", .{text}));
            }
        }
        return 0;
    }

    if (std.mem.eql(u8, command, "enroll")) {
        // 零身份注册：打印 installId / 公钥，便于在面板「IP 授权」页批准
        const manager = try pek.Manager.start(io, gpa, base, .{ .background = false });
        defer manager.destroy();

        var line: [1024]u8 = undefined;
        const install_id = try manager.installId();
        const pubkey = try manager.clientPubKey();
        try stdout(io, try std.fmt.bufPrint(&line, "installId : {s}\n公钥      : {s}\n", .{ install_id, pubkey }));

        manager.enrollNow() catch |err| switch (err) {
            error.Pending => {
                try stdout(io, "状态      : 已提交注册，等待平台管理员批准（面板 → 分发中心 → IP 授权）\n");
                return 0;
            },
            error.AuthUnsupported => {
                try stdout(io, "状态      : 平台未启用 IP 下载授权（旧版本），将使用公开下载\n");
                return 0;
            },
            error.NoStoreUrl => {
                try stderr(io, "未配置 StoreUrl（仅本地缓存模式）\n");
                return 1;
            },
            else => {
                try stdout(io, try std.fmt.bufPrint(&line, "状态      : 失败（{s}）\n", .{@errorName(err)}));
                return 1;
            },
        };
        try stdout(io, "状态      : 已批准（可正常下载数据包）\n");
        return 0;
    }

    if (std.mem.eql(u8, command, "sync")) {
        // 检查更新：本地齐全也会比对目录版本；目录本身受 CatalogMaxAge 约束（--force 强制联网）
        const manager = try pek.Manager.start(io, gpa, base, .{
            .background = false,
            .allow_partial = true,
            .check_updates = true,
            .force_refresh = force_refresh,
        });
        defer manager.destroy();
        try manager.ensureNow();
        try printStatus(io, manager);
        return if (manager.lastError().len > 0) 1 else 0;
    }

    if (std.mem.eql(u8, command, "selfcheck")) {
        const manager = try pek.Manager.start(io, gpa, base, .{ .background = false });
        defer manager.destroy();
        try printStatus(io, manager);

        var scratch: pek.Scratch = .{};
        var buf: [128]u8 = undefined;
        var line: [512]u8 = undefined;
        const samples = [_][]const u8{ "114.114.114.114", "8.8.8.8", "223.5.5.5", "10.0.0.1", "240e:3b7:3273:51d0::1" };
        for (samples) |text| {
            const location = manager.lookupStr(&scratch, text) catch |err| {
                const msg = try std.fmt.bufPrint(&line, "  {s}\t查询失败：{s}\n", .{ text, @errorName(err) });
                try stdout(io, msg);
                continue;
            };
            const msg = try std.fmt.bufPrint(&line, "  {s}\t{s}\t({s})\n", .{
                text, location.displayShort(&buf), location.source.label(),
            });
            try stdout(io, msg);
        }
        return 0;
    }

    if (std.mem.eql(u8, command, "mkxdb")) {
        // 测试/演示用：生成一个最小合法的 IPv4 xdb（一条 1.0.0.0/24 记录）
        if (positional_count < 2) return usage(io, "mkxdb 需要输出路径");
        const out_path = positional[1];
        const region: []const u8 = if (positional_count > 2) positional[2] else "中国|测试省|测试市|测试运营商|CN";
        const records = [_]pek.xdb.TestRecordV4{
            // 覆盖自检/回归样例：114.114.114.114 与 8.8.8.8
            .{ .start = 0x7272_7200, .end = 0x7272_72ff, .region = region },
            .{ .start = 0x0808_0800, .end = 0x0808_08ff, .region = "Australia|Queensland|Brisbane|0|AU" },
        };
        const bytes = try pek.xdb.buildXdbV4(gpa, &records, 1);
        defer gpa.free(bytes);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = out_path, .data = bytes });
        try stdout(io, "已生成最小 xdb\n");
        return 0;
    }

    return usage(io, "未知子命令");
}

fn printStatus(io: std.Io, manager: *pek.Manager) !void {
    var line: [1024]u8 = undefined;
    const cfg = manager.cfg;
    // 公钥留空时也会用注册时 TOFU 学到的平台公钥验签，这里必须如实显示，
    // 否则运维会以为「没验签」而重复排查。
    const pubkey_desc: []const u8 = if (cfg.pubkey.len > 0)
        cfg.pubkey
    else switch (manager.verifyKeySource()) {
        .tofu => "(留空：用注册时 TOFU 学到的平台公钥强制验签)",
        else => "(未配置且尚未注册：本次不校验目录签名)",
    };
    // 镜像：配置优先；留空则展示自动探测结果（没探到就是直连平台）
    const mirror_desc: []const u8 = if (cfg.mirror_url.len > 0)
        cfg.mirror_url
    else if (manager.detectedMirror()) |m|
        m
    else if (cfg.mirror_probe_url.len == 0)
        "(未配置且已关闭自动探测：直连平台)"
    else if (manager.mirrorProbeDone())
        "(未配置：直连平台；自动探测未命中)"
    else
        "(未配置：直连平台；联网时自动探测本机代理)";
    try stdout(io, try std.fmt.bufPrint(&line, "StoreUrl : {s}\nMirrorUrl: {s}\n探测地址 : {s}\nDataDir  : {s}\nCacheDir : {s}\nPubKey   : {s}\n下载IPv6 : {}\n目录TTL  : {d}s（0 = 每次都拉）\n请求超时 : {d}ms（0 = 不限）\n定时检查 : {d}min（0 = 关闭）\n", .{
        cfg.store_url,
        mirror_desc,
        if (cfg.mirror_probe_url.len == 0) "(已关闭)" else cfg.mirror_probe_url,
        cfg.data_dir,
        cfg.cache_dir,
        pubkey_desc,
        cfg.download_v6,
        cfg.catalog_max_age,
        cfg.http_timeout_ms,
        cfg.auto_update_minutes,
    }));

    for ([_]pek.Dataset{ .ip2region_v4, .ip2region_v6, .world, .asn }) |dataset| {
        const state = manager.datasetState(dataset);
        try stdout(io, try std.fmt.bufPrint(&line, "{s:<18} {s}\n", .{
            dataset.label(),
            if (state.path.len > 0) state.path else state.error_text,
        }));
    }
    if (manager.lastError().len > 0) {
        try stdout(io, try std.fmt.bufPrint(&line, "最近错误  : {s}\n", .{manager.lastError()}));
    }
}

fn usage(io: std.Io, reason: []const u8) !u8 {
    var buf: [512]u8 = undefined;
    const text = std.fmt.bufPrint(&buf,
        \\zpk: {s}
        \\
        \\用法：
        \\  zpk lookup <ip>... [--online] [--base <目录>]
        \\  zpk enroll [--base <目录>]
        \\  zpk sync [--force] [--base <目录>]   检查更新（--force 忽略目录 TTL 强制联网）
        \\  zpk online <ip>...             在线 API 兜底查询（ip-api.com）
        \\  zpk csv2db <输入.csv> <输出.dat>   DB-IP CSV → 纯真格式
        \\  zpk selfcheck [--base <目录>]
        \\  zpk version
        \\
        \\公共参数：--base <目录>（默认程序所在目录；身份与缓存落在其下 Data/）
        \\
    , .{reason}) catch "zpk: 用法错误\n";
    try stderr(io, text);
    return 2;
}

fn stdout(io: std.Io, text: []const u8) !void {
    try std.Io.File.stdout().writeStreamingAll(io, text);
}

fn stderr(io: std.Io, text: []const u8) !void {
    try std.Io.File.stderr().writeStreamingAll(io, text);
}

const VERSION = "0.1.0";
