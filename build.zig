// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
const std = @import("std");
const Translator = @import("translate_c").Translator;

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const linkage = b.option(
        std.builtin.LinkMode,
        "linkage",
        "Linkage for library(dynamic or static)",
    ) orelse .dynamic;
    if (target.result.os.tag == .ios and linkage != .static) @panic("You need set linkage static for iOS!");

    const tsan = b.option(bool, "tsan", "Enable ThreadSanitizer") orelse false;
    const test_filters = b.option(
        []const []const u8,
        "test-filter",
        "Only run tests whose name contains this string",
    ) orelse &.{};

    const translate_c = b.dependency("translate_c", .{});
    const translator = Translator.init(translate_c, .{
        .c_source_file = b.path("src/header/luajit_all.h"),
        // Cause C header doesnt depend on target
        .target = target,
        .optimize = optimize,
        .link_system_libs = &.{},
    });
    translator.addIncludePath(b.path("src/header"));
    translator.mod.link_libc = false;

    const is_zig_support_libc = switch (target.result.os.tag) {
        .linux, .macos, .maccatalyst, .freebsd, .netbsd, .openbsd, .wasi => true,
        .windows => target.result.abi == .gnu,
        else => false,
    };
    if (!is_zig_support_libc) std.log.info("Zig doesnt supprort libc in this target, make sure you used --libc or build as static!", .{});

    const mod = b.addModule("luasmt", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "luajit", .module = translator.mod },
        },
        .link_libc = true,
        .sanitize_thread = tsan,
    });

    const lib = b.addLibrary(.{
        .name = "luasmt",
        .linkage = linkage,
        .root_module = mod,
    });
    lib.linker_allow_shlib_undefined = true;

    // Cause lua require don't need prefix lib and only support .dll and .so
    const out_filename = b.fmt("{s}{s}{s}", .{
        if ((linkage == .static and target.result.os.tag != .windows) or target.result.abi.isAndroid()) "lib" else "",
        lib.name,
        switch (target.result.os.tag) {
            .windows => if (linkage == .dynamic) ".dll" else ".lib",
            else => if (linkage == .dynamic) ".so" else ".a",
        },
    });

    const os_tag = if (target.result.abi.isAndroid())
        "android"
    else
        @tagName(target.result.os.tag);

    const target_dir_name = b.fmt("{s}-{s}-{s}", .{
        @tagName(target.result.cpu.arch),
        os_tag,
        @tagName(target.result.abi),
    });
    const install_lib = b.addInstallArtifact(lib, .{
        .dest_dir = .{
            .override = .{
                .custom = target_dir_name,
            },
        },
        .dest_sub_path = out_filename,
        .implib_dir = .disabled,
    });

    // Cause windows need link to compile
    if (target.result.os.tag == .windows) {
        const dlltool_arch = switch (target.result.cpu.arch) {
            .x86_64 => "i386:x86-64",
            .x86 => "i386",
            .aarch64 => "arm64",
            else => @panic("Unsupported Windows architecture"),
        };
        const dlltool = b.addSystemCommand(&.{
            b.graph.zig_exe,
            "dlltool",
            "-d",
        });
        dlltool.addFileArg(b.path("winlua.def"));
        dlltool.addArgs(&.{ "-m", dlltool_arch, "-l" });
        const import_lib = dlltool.addOutputFileArg("lua_import.lib");

        lib.root_module.addObjectFile(import_lib);
    }

    b.getInstallStep().dependOn(&install_lib.step);

    const inst = b.addInstallFileWithDir(
        b.path("src/luasmt.d.lua"),
        .{
            .custom = target_dir_name,
        },
        "luasmt.d.lua",
    );
    b.getInstallStep().dependOn(&inst.step);

    if (linkage == .static) {
        b.getInstallStep().dependOn(&b.addInstallFileWithDir(b.path("src/luasmt.h"), .{
            .custom = target_dir_name,
        }, "luasmt.h").step);
    }

    const test_step = b.step("test", "Run tests");

    if (b.lazyDependency("luajit_build", .{
        .target = target,
        .optimize = .fast,
    })) |luajit_build| {
        const lua_lib = luajit_build.artifact("lua");

        const test_translator = Translator.init(translate_c, .{
            .c_source_file = b.path("src/header/luajit_all.h"),
            .target = target,
            .optimize = optimize,
            .link_system_libs = &.{},
        });
        test_translator.addIncludePath(lua_lib.getEmittedIncludeTree());

        const test_mod = b.createModule(.{
            .root_source_file = b.path("src/test.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "luajit", .module = translator.mod },
            },
            .link_libc = true,
            .sanitize_thread = tsan,
        });
        test_mod.linkLibrary(lua_lib);

        const tests = b.addTest(.{
            .root_module = test_mod,
            .filters = test_filters,
        });
        // Lets Lua's ffi.C resolve luasmt_get from the test binary.
        tests.rdynamic = true;

        const run_tests = b.addRunArtifact(tests);
        run_tests.has_side_effects = true;

        test_step.dependOn(&run_tests.step);
    }
}
