const std = @import("std");

pub fn build(b: *std.Build) !void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{ .preferred_optimize_mode = .fast });

    // 平台后端: generic/platform.zig 经 "backend" 模块别名注入(comptime 静态分派)。
    const backend_name = b.option([]const u8, "backend", "平台后端: sdl(默认) | headless") orelse "sdl";
    const is_headless = std.mem.eql(u8, backend_name, "headless");

    const mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });

    // generic 共享类型模块: 后端文件以 @import("generic").xxx 引用(不越模块根)。
    const generic_mod = b.createModule(.{
        .root_source_file = b.path("src/generic/generic.zig"),
        .target = target,
        .optimize = optimize,
    });

    const backend_mod = if (is_headless)
        b.createModule(.{
            .root_source_file = b.path("src/generic/headless/headless.zig"),
            .target = target,
            .optimize = optimize,
        })
    else
        b.createModule(.{
            .root_source_file = b.path("src/generic/sdl/sdl.zig"),
            .target = target,
            .optimize = optimize,
        });
    backend_mod.addImport("generic", generic_mod);
    mod.addImport("backend", backend_mod);
    mod.addImport("generic", generic_mod);

    const exe = b.addExecutable(.{ .name = "insight", .root_module = mod });

    // FreeType(infra/font.zig 文字栅格化): Windows 上由 external/freetype 子模块源码
    // 构建静态库(产物在 build/freetype/freetype.lib, 脚本与 SDL 同款 CMake+zig cc 流程)。
    // 非 Windows 沿用系统库; macOS 上 Homebrew 安装在 /opt/homebrew。
    if (target.result.os.tag == .windows) {
        const ft_build = b.addSystemCommand(&.{ "powershell", "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", "build/freetype-build.ps1" });
        exe.step.dependOn(&ft_build.step);
        mod.addLibraryPath(b.path("build/freetype"));
    } else {
        mod.addLibraryPath(.{ .cwd_relative = "/opt/homebrew/lib" });
        mod.addRPath(.{ .cwd_relative = "/opt/homebrew/lib" });
    }
    mod.linkSystemLibrary("freetype", .{});

    if (!is_headless) {
        // SDL3: 由 external/SDL 子模块源码构建的共享库(产物在 build/sdl)。构建命令:
        //   cmake -S external/SDL -B build/sdl -DCMAKE_BUILD_TYPE=Release \
        //     -DSDL_TESTS=OFF -DSDL_EXAMPLES=OFF -DSDL_SHARED=ON -DSDL_STATIC=OFF \
        //     -DSDL_FRAMEWORK=OFF -DSDL_INSTALL=OFF
        //   cmake --build build/sdl -j
        // 跨平台时 Windows 产物为 SDL3.dll + libSDL3.dll.a(mingw), Linux 为 libSDL3.so。
        const os_tag = target.result.os.tag;
        if (os_tag == .windows) {
            exe.root_module.addObjectFile(b.path("build/sdl/libSDL3.dll.a"));

            // 运行时 DLL 装到 exe 旁边。
            const dll = b.addInstallFileWithDir(b.path("build/sdl/SDL3.dll"), .bin, "SDL3.dll");
            b.getInstallStep().dependOn(&dll.step);
        } else {
            // macOS/Linux: 链接 dylib, rpath 指向构建产物(开发期)。
            // 分发时改为 addRPathSpecial("@executable_path") + 安装 dylib 到 bin。
            exe.root_module.addObjectFile(b.path("build/sdl/libSDL3.dylib"));
            exe.root_module.addRPath(b.path("build/sdl"));
        }
    }

    b.installArtifact(exe);

    // 资产目录装到产物旁(打包布局: zig-out/bin/asset/...)。
    // 直接运行 exe 时请在包含 asset/ 的目录执行, 或给 --ui 传绝对路径。
    const assets = b.addInstallDirectory(.{
        .source_dir = b.path("asset"),
        .install_dir = .bin,
        .install_subdir = "asset",
    });
    b.getInstallStep().dependOn(&assets.step);

    const run = b.addRunArtifact(exe);
    run.setCwd(b.path(".")); // zig build run 以项目根为工作目录(相对路径 asset/ui/open.json 得以解析)
    run.addPassthruArgs();
    run.step.dependOn(b.getInstallStep());
    b.step("run", "运行 insight(透传参数, 如 zig build run -- --smoke 120; 无 GPU 后端验证用 -Dbackend=headless)").dependOn(&run.step);
}
