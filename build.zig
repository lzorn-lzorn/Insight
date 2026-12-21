const std = @import("std");

pub fn build(b: *std.Build) !void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{ .preferred_optimize_mode = .fast });

    const mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });

    const exe = b.addExecutable(.{ .name = "insight", .root_module = mod });

    // SDL3：由 external/SDL 源码构建的共享库（CMake + zig cc，产物在 build/sdl）。
    // 前置步骤：cmake -S external/SDL -B build/sdl -G Ninja -DCMAKE_TOOLCHAIN_FILE=build/zig-toolchain.cmake ...
    exe.root_module.addObjectFile(b.path("build/sdl/libSDL3.dll.a"));

    // 运行时 DLL 装到 exe 旁边。
    const dll = b.addInstallFileWithDir(b.path("build/sdl/SDL3.dll"), .bin, "SDL3.dll");
    b.getInstallStep().dependOn(&dll.step);

    b.installArtifact(exe);

    const run = b.addRunArtifact(exe);
    run.addPassthruArgs();
    run.step.dependOn(b.getInstallStep());
    b.step("run", "运行 insight（透传参数，如 zig build run -- --smoke 120）").dependOn(&run.step);
}
