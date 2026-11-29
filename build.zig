const std = @import("std");

pub fn build(b: *std.Build) !void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const docker = b.option(bool, "docker", "Build for Docker container") orelse false;
    const llama_enabled = b.option(bool, "llama", "Link llama.cpp for in-process inference (native only)") orelse false;

    const build_options = createBuildInfoOptions(b);
    build_options.addOption(bool, "docker", docker);
    build_options.addOption(bool, "slow_tests", false);
    build_options.addOption(bool, "llama", llama_enabled);

    const exe = addPunyExecutable(b, "puny", target, optimize, build_options);

    b.installArtifact(exe);

    const run_step = b.step("run", "Run the app");
    const run_cmd = b.addRunArtifact(exe);
    run_step.dependOn(&run_cmd.step);
    run_cmd.step.dependOn(b.getInstallStep());

    run_cmd.addPassthruArgs();

    const exe_tests = b.addTest(.{
        .root_module = exe.root_module,
        .test_runner = .{ .path = b.path("src/testing/custom_test_runner.zig"), .mode = .server },
    });

    const run_exe_tests = b.addRunArtifact(exe_tests);
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_exe_tests.step);

    const test_coverage_step = b.step("test-coverage", "Build test binary for coverage");
    const coverage_exe = b.addTest(.{
        .root_module = exe.root_module,
        .test_runner = .{ .path = b.path("src/testing/custom_test_runner.zig"), .mode = .simple },
        .use_llvm = true,
    });
    b.installArtifact(coverage_exe);
    test_coverage_step.dependOn(b.getInstallStep());

    const docker_step = b.step("docker", "Build Docker image");
    const docker_build = b.addSystemCommand(&.{
        b.graph.zig_exe,
        "build",
        "-Ddocker",
        "-Doptimize=small",
        "-Dtarget=x86_64-linux",
    });

    const dockerfile_step = b.step("generate-dockerfile", "Generate Dockerfile for container builds");
    const generate_dockerfile = b.addWriteFiles();
    _ = generate_dockerfile.add("Dockerfile",
        \\# Use a minimal base image
        \\FROM alpine:latest
        \\
        \\# Install necessary runtime dependencies
        \\RUN apk add --no-cache \
        \\    ca-certificates \
        \\    curl
        \\
        \\# Create a non-root user
        \\RUN addgroup -g 1001 -S puny && \
        \\    adduser -S -D -H -u 1001 -s /sbin/nologin puny -G puny
        \\
        \\# Copy the binary from the build artifacts
        \\COPY zig-out/bin/puny /usr/local/bin/puny
        \\
        \\# Make the binary executable
        \\RUN chmod +x /usr/local/bin/puny
        \\
        \\# Create a writable home/config directory for the non-root user.
        \\RUN mkdir -p /app && chown -R puny:puny /app
        \\ENV HOME=/app
        \\
        \\# Switch to non-root user
        \\USER puny
        \\
        \\# Set the working directory
        \\WORKDIR /app
        \\
        \\# Set the entrypoint
        \\ENTRYPOINT ["/usr/local/bin/puny"]
    );
    dockerfile_step.dependOn(&generate_dockerfile.step);

    const dockerfile_path = generate_dockerfile.getDirectory().path(b, "Dockerfile");
    const docker_build_image = b.addSystemCommand(&.{
        "docker", "build", "-t", "puny:local", "--file",
    });
    docker_build_image.addFileArg(dockerfile_path);
    docker_build_image.addArg(".");
    docker_build_image.step.dependOn(&docker_build.step);
    docker_build_image.step.dependOn(dockerfile_step);
    docker_step.dependOn(&docker_build_image.step);

    const install_release = b.addExecutable(.{
        .name = "install_release",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/install_release.zig"),
            .target = b.graph.host,
            .optimize = .debug,
        }),
    });

    addInstallStep(b, target, build_options, install_release, "install-release", "Build small and install to $HOME/.local/bin", .small);
    addInstallStep(b, target, build_options, install_release, "install-release-safe", "Build safe and install to $HOME/.local/bin", .safe);
    addInstallStep(b, target, build_options, install_release, "install-release-fast", "Build fast and install to $HOME/.local/bin", .fast);
    addInstallStep(b, target, build_options, install_release, "install-debug", "Build Debug and install to $HOME/.local/bin", .debug);

    const test_regression_step = b.step("test-regression", "Run cross-platform builds, unit tests, and regression tests");

    const cross_targets = [_][]const u8{
        "x86_64-linux",
        "aarch64-linux",
        "x86_64-macos",
        "aarch64-macos",
        "x86_64-windows-gnu",
        "aarch64-windows-gnu",
    };

    for (cross_targets) |triple| {
        const cross_query = try std.Target.Query.parse(.{ .arch_os_abi = triple });
        const cross_target = b.resolveTargetQuery(cross_query);
        const cross_exe = addPunyExecutable(b, b.fmt("puny-{s}", .{triple}), cross_target, optimize, build_options);
        const cross_step = b.step(b.fmt("build-{s}", .{triple}), b.fmt("Build for {s}", .{triple}));
        cross_step.dependOn(&cross_exe.step);
        test_regression_step.dependOn(cross_step);
    }

    const native_build_step = b.step("build-native", "Build native binary");
    native_build_step.dependOn(&exe.step);
    test_regression_step.dependOn(native_build_step);

    test_regression_step.dependOn(test_step);

    // Rooted at main.zig so test files under src/testing can import the whole
    // source tree; the slow_tests option selects which aggregator main.zig uses.
    const slow_build_options = createBuildInfoOptions(b);
    slow_build_options.addOption(bool, "docker", docker);
    slow_build_options.addOption(bool, "slow_tests", true);
    slow_build_options.addOption(bool, "llama", llama_enabled);

    const slow_tests_root = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    slow_tests_root.addOptions("build_options", slow_build_options);
    if (target.result.os.tag == .windows) {
        slow_tests_root.linkSystemLibrary("psapi", .{});
    }

    const slow_tests = b.addTest(.{
        .root_module = slow_tests_root,
        .test_runner = .{ .path = b.path("src/testing/custom_test_runner.zig"), .mode = .server },
    });

    const run_slow_tests = b.addRunArtifact(slow_tests);
    test_regression_step.dependOn(&run_slow_tests.step);

    const regression_checker = b.addExecutable(.{
        .name = "regression_checker",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/regression_checker.zig"),
            .target = b.graph.host,
            .optimize = .debug,
        }),
    });

    const run_regression = b.addRunArtifact(regression_checker);
    run_regression.addArtifactArg(exe);
    run_regression.addFileArg(b.path("tests/regression.json"));
    test_regression_step.dependOn(&run_regression.step);

    const integration_checker = b.addExecutable(.{
        .name = "integration_checker",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/integration_checker.zig"),
            .target = b.graph.host,
            .optimize = .debug,
        }),
    });

    const run_integration = b.addRunArtifact(integration_checker);
    run_integration.addArtifactArg(exe);
    run_integration.addFileArg(b.path("tests/integration.json"));
    const test_integration_step = b.step("test-integration", "Run integration tests against all provider/model combos");
    test_integration_step.dependOn(&run_integration.step);

    const enqueue_pty = b.addExecutable(.{
        .name = "enqueue_pty",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/enqueue_pty.zig"),
            .target = b.graph.host,
            .optimize = .debug,
            .link_libc = true,
        }),
    });

    const run_pty = b.addRunArtifact(enqueue_pty);
    run_pty.addArtifactArg(exe);
    run_pty.has_side_effects = true;
    const test_pty_step = b.step("test-pty", "Run end-to-end tests that need a terminal (POSIX)");
    test_pty_step.dependOn(&run_pty.step);

    // `build()` runs in full regardless of which step ends up being executed,
    // so an unconditional b.lazyDependency call here would make plain
    // `zig build` and `zig build test` fetch openapi2zig too — build.zig has
    // no way to learn which steps were requested before build() returns.
    // Require this flag alongside the step name to opt in to the fetch.
    const regenerate_providers = b.option(
        bool,
        "regenerate-providers",
        "Fetch openapi2zig and regenerate the provider clients (required by `zig build regenerate-providers`)",
    ) orelse false;

    const regenerate_step = b.step("regenerate-providers", "Re-generate provider clients from OpenAPI specs (requires -Dregenerate-providers=true)");
    if (regenerate_providers) {
        if (b.lazyDependency("openapi2zig", .{
            .target = b.graph.host,
            .optimize = .safe,
        })) |openapi2zig| {
            const generate_providers = b.addExecutable(.{
                .name = "generate_providers",
                .root_module = b.createModule(.{
                    .root_source_file = b.path("tools/generate_providers.zig"),
                    .target = b.graph.host,
                    .optimize = .safe,
                }),
            });
            generate_providers.root_module.addImport("openapi2zig", openapi2zig.module("openapi2zig"));

            const run_generate_providers = b.addRunArtifact(generate_providers);
            // It rewrites files under src/providers, so it must run every time
            // rather than being cached away.
            run_generate_providers.has_side_effects = true;
            run_generate_providers.setCwd(b.path("."));
            regenerate_step.dependOn(&run_generate_providers.step);
        }
    } else {
        regenerate_step.dependOn(&b.addFail("pass -Dregenerate-providers=true to fetch openapi2zig and regenerate the provider clients").step);
    }
}

fn addPunyExecutable(
    b: *std.Build,
    name: []const u8,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    build_options: *std.Build.Step.Options,
) *std.Build.Step.Compile {
    const exe = b.addExecutable(.{
        .name = name,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            // Size builds have no debug info or stack tracing, so unwind
            // tables are dead weight there; dropping them costs no speed.
            .unwind_tables = if (optimize == .small) .none else null,
        }),
    });
    exe.root_module.addOptions("build_options", build_options);

    if (target.result.os.tag == .windows) {
        exe.root_module.linkSystemLibrary("psapi", .{});
        // Only Windows executables can carry an icon; Mach-O and ELF binaries have no such resource.
        exe.root_module.addWin32ResourceFile(.{ .file = b.path("src/resources/puny.rc") });
    }

    return exe;
}

fn addInstallStep(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    build_options: *std.Build.Step.Options,
    install_release: *std.Build.Step.Compile,
    step_name: []const u8,
    description: []const u8,
    optimize: std.lang.Optimize,
) void {
    const exe = addPunyExecutable(b, "puny", target, optimize, build_options);
    const install_step = b.step(step_name, description);
    const install = b.addRunArtifact(install_release);
    install.setName(b.fmt("install puny ({s})", .{@tagName(optimize)}));
    install.addFileArg(exe.getEmittedBin());
    install.addDirectoryArg2(.{ .relative = .{ .base = .install_prefix } }, .{ .make_absolute = true });
    install.addDirectoryArg2(b.path("zig-out"), .{ .make_absolute = true });
    install.addArg(exe.out_filename);
    install.has_side_effects = true;
    install_step.dependOn(&install.step);
}

fn createBuildInfoOptions(b: *std.Build) *std.Build.Step.Options {
    const options = b.addOptions();
    const io = b.graph.io;
    // The version, commit and dirty flag come from Git state the build cache
    // cannot track, so rerun configuration on every build to keep them fresh.
    b.graph.poisonCache();
    const package_version = getPackageVersion(b.allocator, io) orelse "unknown";
    const git_tag = getGitOutput(b.allocator, io, &.{ "git", "describe", "--tags", "--abbrev=0" }) orelse b.fmt("v{s}", .{package_version});
    const git_commit = getGitOutput(b.allocator, io, &.{ "git", "rev-parse", "--short", "HEAD" }) orelse "unknown";
    const dirty = isGitDirty(b.allocator, io);
    const version = if (std.mem.startsWith(u8, git_tag, "v")) git_tag[1..] else git_tag;

    options.addOption([]const u8, "VERSION", version);
    options.addOption([]const u8, "GIT_COMMIT", git_commit);
    options.addOption(bool, "DIRTY", dirty);

    return options;
}

fn getPackageVersion(allocator: std.mem.Allocator, io: std.Io) ?[]const u8 {
    const content = std.Io.Dir.cwd().readFileAlloc(io, "build.zig.zon", allocator, .limited(64 * 1024)) catch return null;
    const marker = ".version = \"";
    const start = std.mem.indexOf(u8, content, marker) orelse return null;
    const version_start = start + marker.len;
    const version_end = std.mem.indexOfScalarPos(u8, content, version_start, '"') orelse return null;
    return content[version_start..version_end];
}

fn isGitDirty(allocator: std.mem.Allocator, io: std.Io) bool {
    const output = getGitOutput(allocator, io, &.{ "git", "status", "--porcelain" }) orelse return false;
    return output.len > 0;
}

fn getGitOutput(allocator: std.mem.Allocator, io: std.Io, argv: []const []const u8) ?[]const u8 {
    const result = std.process.run(allocator, io, .{
        .argv = argv,
        .stdout_limit = .limited(1024 * 1024),
        .stderr_limit = .limited(16 * 1024),
    }) catch return null;
    defer allocator.free(result.stderr);

    switch (result.term) {
        .exited => |code| {
            if (code == 0) {
                return std.mem.trim(u8, result.stdout, " \t\n\r");
            } else {
                allocator.free(result.stdout);
                return null;
            }
        },
        else => {
            allocator.free(result.stdout);
            return null;
        },
    }
}
