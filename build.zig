const std = @import("std");
const builtin = @import("builtin");
const docgen = @import("kw_docgen").build_docgen;
const http_template = @import("kw_http_template").build_templates;

const App = struct {
    exe_mod: *std.Build.Module,
    lib_mod: *std.Build.Module,
};

/// Build the app module graph (library + exe) for the given target. Called once for the
/// installed target and, on cross builds, a second time for the build host so the docgen
/// generators have a host-runnable copy of the app to introspect. Only the primary call
/// may expose the public "kwatcher_afk" module (`expose_lib`).
fn wireApp(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    ui: bool,
    include_metrics: bool,
    build_options: *std.Build.Module,
    expose_lib: bool,
) App {
    const lib_opts = std.Build.Module.CreateOptions{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = target.result.os.tag == .linux,
    };
    const lib_mod = if (expose_lib)
        b.addModule("kwatcher_afk", lib_opts)
    else
        b.createModule(lib_opts);

    const exe_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = target.result.os.tag == .linux,
    });

    // Dependencies:
    // 1st Party:
    // Every kw package forwards `.metrics` to its siblings; in workspace mode they all
    // resolve to the same checkouts, so the value must match across every call here or
    // the graph ends up with two differently-configured kw-core instances.
    const kw_core_dep = b.dependency("kw_core", .{ .metrics = include_metrics, .target = target, .optimize = optimize });
    const kw_core = kw_core_dep.module("kw-core");
    const kwatcher = b.dependency("kwatcher", .{ .metrics = include_metrics, .target = target, .optimize = optimize }).module("kwatcher");
    const kw_amqp = b.dependency("kw_amqp", .{ .metrics = include_metrics, .target = target, .optimize = optimize }).module("kw-amqp");
    const kw_cache = b.dependency("kw_cache", .{ .metrics = include_metrics, .target = target, .optimize = optimize }).module("kw-cache");
    const kw_cron = b.dependency("kw_cron", .{ .metrics = include_metrics, .target = target, .optimize = optimize }).module("kw-cron");
    const kw_protocol = b.dependency("kw_protocol", .{ .metrics = include_metrics, .target = target, .optimize = optimize }).module("kw-protocol");
    const kw_signal = b.dependency("kw_signal", .{ .metrics = include_metrics, .target = target, .optimize = optimize }).module("kw-signal");
    // Imports:
    // Internal:
    exe_mod.addImport("kwatcher-afk", lib_mod);
    // The entrypoint copy is built explicitly (not derived), so the options module must be
    // wired here rather than relying on `deriveEntrypoint`'s import mirroring.
    exe_mod.addImport("build_options", build_options);
    // Schema codegen: schema/afk.dfl -> the afk-schema module, by the
    // project compiler of package.dfl (dfl with Zettel's extension), against
    // kw-core's schema sources as a foreign import, so the whole tree shares
    // one Context/ZettelError.
    const compiler = SchemaCompiler.init(b, kw_core_dep);
    const afk_schema = compiler.module(.{
        .name = "afk-schema",
        .root = "kwatcher:afk",
        .dir = b.path("schema"),
        .lockfile = b.path("zettel.lock"),
        .target = target,
        .optimize = optimize,
    });
    // 1st Party (kwatcher packages, wired into both the exe and library modules):
    inline for (.{ exe_mod, lib_mod }) |m| {
        m.addImport("kw-core", kw_core);
        m.addImport("kwatcher", kwatcher);
        m.addImport("kw-amqp", kw_amqp);
        m.addImport("kw-cache", kw_cache);
        m.addImport("kw-cron", kw_cron);
        m.addImport("kw-protocol", kw_protocol);
        m.addImport("kw-signal", kw_signal);
        m.addImport("afk-schema", afk_schema);
    }
    // 3rd Party: the whole X stack links statically (libxcb + its Xau/Xdmcp
    // auth deps) — shared objects would break static-linking targets (the CI
    // container is musl) and drag runtime .so dependencies into the binary.
    switch (target.result.os.tag) {
        .windows => {},
        .linux => {
            switch (target.result.cpu.arch) {
                .aarch64 => {
                    lib_mod.addObjectFile(b.path("vendor/libxdmcp/aarch64/libXdmcp.a"));
                    lib_mod.addObjectFile(b.path("vendor/libxau/aarch64/libXau.a"));
                    lib_mod.addObjectFile(b.path("vendor/libxcb/aarch64/libxcb.a"));
                    lib_mod.addObjectFile(b.path("vendor/libxcb/aarch64/libxcb-screensaver.a"));
                },
                .x86_64 => {
                    lib_mod.addObjectFile(b.path("vendor/libxdmcp/x86_64/libXdmcp.a"));
                    lib_mod.addObjectFile(b.path("vendor/libxau/x86_64/libXau.a"));
                    lib_mod.addObjectFile(b.path("vendor/libxcb/x86_64/libxcb.a"));
                    lib_mod.addObjectFile(b.path("vendor/libxcb/x86_64/libxcb-screensaver.a"));
                },
                else => std.log.warn("Unsupported arch", .{}),
            }
        },
        else => std.log.warn("Afk tracking functionality is currently stubbed on systems other than Windows.", .{}),
    }

    if (ui) {
        // Runtime-facing introspection UI modules: the generic core, the HTTP backend that
        // renders the UI itself, and the cron backend for the Timers tab.
        const kw_docgen_dep = b.dependency("kw_docgen", .{ .metrics = include_metrics, .target = target, .optimize = optimize });
        const kw_docgen_http_dep = b.dependency("kw_docgen_http", .{ .metrics = include_metrics, .target = target, .optimize = optimize });
        const kw_docgen_cron_dep = b.dependency("kw_docgen_cron", .{ .metrics = include_metrics, .target = target, .optimize = optimize });
        const kw_http = b.dependency("kw_http", .{ .metrics = include_metrics, .target = target, .optimize = optimize }).module("kw-http");
        // The introspect mount's OIDC verification: the auth-oidc middleware
        // plus the http-client egress driver that feeds its discovery store.
        const kw_auth_oidc = b.dependency("kw_auth_oidc", .{ .metrics = include_metrics, .target = target, .optimize = optimize }).module("kw-auth-oidc");
        const kw_http_client = b.dependency("kw_http_client", .{ .metrics = include_metrics, .target = target, .optimize = optimize }).module("kw-http-client");
        const kw_introspect = kw_docgen_dep.module("kw-introspect");
        const kw_introspect_http = kw_docgen_http_dep.module("kw-introspect--http");
        const kw_introspect_cron = kw_docgen_cron_dep.module("kw-introspect--cron");

        // One shared zmpl-backed template module covering every contributing package's
        // templates, so all `WithTemplates` lookups (core + http + cron prefixes) resolve.
        const kw_http_template = http_template.wire(b, .{
            .metrics = include_metrics,
            .target = target,
            .optimize = optimize,
            .sources = &.{
                http_template.packageSource(kw_docgen_dep, "core", &.{"templates"}),
                http_template.packageSource(kw_docgen_http_dep, "http", &.{"templates"}),
                http_template.packageSource(kw_docgen_cron_dep, "cron", &.{"templates"}),
            },
        });
        kw_introspect.addImport("kw-http-template", kw_http_template);
        kw_introspect_http.addImport("kw-http-template", kw_http_template);
        kw_introspect_cron.addImport("kw-http-template", kw_http_template);

        exe_mod.addImport("kw-http", kw_http);
        exe_mod.addImport("kw-auth-oidc", kw_auth_oidc);
        exe_mod.addImport("kw-http-client", kw_http_client);
        exe_mod.addImport("kw-introspect", kw_introspect);
        exe_mod.addImport("kw-introspect--http", kw_introspect_http);
        exe_mod.addImport("kw-introspect--cron", kw_introspect_cron);
    }

    return .{ .exe_mod = exe_mod, .lib_mod = lib_mod };
}

pub fn build(b: *std.Build) !void {
    // Options
    const include_metrics = b.option(bool, "metrics", "Include metrics generation in code.") orelse false;
    const build_all = b.option(bool, "all", "Build all components. You can still disable individual components") orelse false;
    const build_exe = b.option(bool, "exe", "Build the application executable") orelse build_all;
    const build_static_library = b.option(bool, "lib", "Build a static library object") orelse build_all;
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const strip = b.option(bool, "strip", "Leave out the debug info, about a quarter of the compile time");
    const ui = b.option(bool, "ui", "Build the private introspection UI into the binary") orelse (optimize == .debug);

    const opts = b.addOptions();
    opts.addOption(bool, "ui", ui);
    const build_options = opts.createModule();

    const check = b.step("check", "Build without generating artifacts.");

    const app = wireApp(b, target, optimize, ui, include_metrics, build_options, true);

    // Artifacts:
    const exe = b.addExecutable(.{
        .name = "kwatcher-afk",
        .root_module = app.exe_mod,
        .use_llvm = true, // Due to https://github.com/ziglang/zig/issues/24181
    });
    if (build_exe) {
        exe.root_module.strip = strip;
        b.installArtifact(exe);
    }

    const lib = b.addLibrary(.{
        .name = "lib-kwatcher-afk",
        .root_module = app.lib_mod,
        .linkage = .static,
    });
    if (build_static_library) {
        b.installArtifact(lib);
    }

    const tests = b.addTest(.{
        .root_module = app.lib_mod,
        .use_llvm = true, // Due to https://github.com/ziglang/zig/issues/24181
    });

    const run_tests = b.addRunArtifact(tests);

    const install_docs = b.addInstallDirectory(
        .{
            .source_dir = lib.getEmittedDocs(),
            .install_dir = .prefix,
            .install_subdir = "docs",
        },
    );

    const fmt = b.addFmt(.{
        .paths = b.pathList(&.{
            "src/",
            "build.zig",
            "build.zig.zon",
        }),
        .check = true,
    });

    // Steps:
    check.dependOn(&lib.step);
    check.dependOn(&exe.step);

    const test_step = b.step("test", "Run the unit tests.");
    test_step.dependOn(&run_tests.step);
    // - fmt
    const fmt_step = b.step("fmt", "Check formatting");
    fmt_step.dependOn(&fmt.step);
    check.dependOn(fmt_step);
    b.getInstallStep().dependOn(fmt_step);
    // - docs
    const docs_step = b.step("docs", "Generate docs");
    docs_step.dependOn(&install_docs.step);
    docs_step.dependOn(&lib.step);

    // Docgen generator graph. The generators run on the build host and `@import` the app to
    // introspect its drivers, so everything they compile against must be host-runnable. When
    // building natively the installed app graph already satisfies that and `docgen.wire`
    // derives the entrypoint from it; for any `-Dtarget`/`-Dcpu` override a dedicated host
    // copy of the app (and host-target backends) is built purely for the generators.
    // The generator only runs while building, for a moment, so it is always built
    // in debug. It can use the app's own modules if those are native and in debug.
    const native = target.query.isNative() and optimize == .debug;
    const gen_target = if (native) target else b.graph.host;

    const kw_docgen_amqp = b.dependency("kw_docgen_amqp", .{ .metrics = include_metrics, .target = gen_target, .optimize = .debug }).module("kw-docgen--amqp");
    const kw_docgen_cron = b.dependency("kw_docgen_cron", .{ .metrics = include_metrics, .target = gen_target, .optimize = .debug }).module("kw-docgen--cron");

    const entrypoint: ?*std.Build.Module = if (native)
        null
    else
        wireApp(b, b.graph.host, .debug, ui, include_metrics, build_options, false).exe_mod;

    const docs = docgen.wire(b, .{
        .metrics = include_metrics,
        .target = gen_target,
        .optimize = .debug,
        .consumer = app.exe_mod,
        .entrypoint = entrypoint,
        // Kinds without a backend entry (internal, signal) are skipped by the
        // generator — no placeholder backends needed.
        .backends = &.{
            .{ .kind = "cron", .module = kw_docgen_cron },
            .{ .kind = "amqp", .module = kw_docgen_amqp },
        },
    });

    test_step.dependOn(docs.docgen_tests);

    // ZPack layout locking (zettel docs/zpack.md §9): ztl-lock locks new
    // schema versions in zettel.lock; ztl-verify is the pre-push gate, the
    // strict check, which fails when a locked version's wire layout or closure
    // drifts from zettel.lock or a version is unlocked. Foreign schemas stay
    // their owners' to lock.
    const kw_core_dep = b.dependency("kw_core", .{ .metrics = include_metrics, .target = target, .optimize = optimize });
    const compiler = SchemaCompiler.init(b, kw_core_dep);
    const lock = compiler.check("kwatcher-afk ztl-lock", "kwatcher:afk");
    lock.has_side_effects = true;
    lock.addArg("--lock");
    lock.addPassthruArgs();
    b.step("ztl-lock", "Lock new schema versions in zettel.lock (-- --zettel:relock NAME:V republishes one)").dependOn(&lock.step);

    const verify = compiler.check("kwatcher-afk ztl-verify", "kwatcher:afk");
    verify.addArg("--zettel:check-locks");
    verify.expectExitCode(0);
    b.step("ztl-verify", "Check every schema version is locked in zettel.lock, with its layout and closure").dependOn(&verify.step);
}

/// Runs the project compiler of this DFL package (package.dfl) through
/// kw-core's zettel-compile tool. dfl is found when the build runs, in
/// `zig build --search-prefix DIR`'s DIR/bin, else on PATH.
const SchemaCompiler = struct {
    b: *std.Build,
    kw_core: *std.Build.Dependency,
    tool: *std.Build.Step.Compile,
    /// What `dfl compiler` prints: the command of the project compiler, whose
    /// path is keyed by Zettel's extension sources. pkgdfl.lock doesn't pin
    /// those (Zettel is a lazy dependency) and no other run has them as
    /// inputs, so a cached one sees them change by this file.
    lock_check: std.Build.LazyPath,

    const Schema = struct {
        name: []const u8,
        root: []const u8,
        dir: std.Build.LazyPath,
        lockfile: std.Build.LazyPath,
        target: std.Build.ResolvedTarget,
        optimize: std.lang.Optimize,
    };

    fn init(b: *std.Build, kw_core: *std.Build.Dependency) SchemaCompiler {
        const tool = b.addExecutable(.{
            .name = "zettel-compile",
            .root_module = b.createModule(.{
                .root_source_file = kw_core.namedLazyPath("zettel-compile"),
                .target = b.graph.host,
                .optimize = .debug,
            }),
        });
        const run = b.addRunArtifact(tool);
        run.setName("dfl compiler kwatcher-afk (pkgdfl.lock)");
        run.has_side_effects = true;
        run.addArg("--command");
        const lock_check = run.addOutputFileArg("compiler-command");
        addPackageArgs(b, run);
        return .{ .b = b, .kw_core = kw_core, .tool = tool, .lock_check = lock_check };
    }

    fn addPackageArgs(b: *std.Build, run: *std.Build.Step.Run) void {
        run.addFileArg2(b.findProgramLazy(.{ .names = &.{"dfl"} }), .{ .make_absolute = true });
        run.addArg(b.graph.zig_exe);
        run.addDirectoryArg2(b.path("."), .{ .make_absolute = true });
    }

    fn compile(self: SchemaCompiler, name: []const u8) *std.Build.Step.Run {
        const b = self.b;
        const run = b.addRunArtifact(self.tool);
        run.setName(b.fmt("zettel-compile {s}", .{name}));
        addPackageArgs(b, run);
        run.addFileInput(b.path("package.dfl"));
        run.addFileInput(b.path("pkgdfl.lock"));
        run.addFileInput(self.lock_check);
        return run;
    }

    /// The module generated from the schemas of `options.dir`, checked
    /// against their lockfile.
    fn module(self: SchemaCompiler, options: Schema) *std.Build.Module {
        const b = self.b;
        const gen = self.compile(options.name);
        gen.addArgs(&.{ "--cache=off", "--root", options.root });
        gen.addDirectoryArg(b.addWriteFiles().addCopyDirectory(options.dir, "schema", .{}));
        gen.addArg("--import");
        gen.addPrefixedDirectoryArg("kw-core-schema=", self.kw_core.namedLazyPath("schema-dir"));
        gen.addArg("--zettel:lockfile");
        gen.addFileArg(options.lockfile);
        gen.addArg("-o");
        const generated = b.createModule(.{
            .root_source_file = gen.addOutputFileArg(b.fmt("{s}.zig", .{options.name})),
            .target = options.target,
            .optimize = options.optimize,
        });
        generated.addImport("kw-core-schema", self.kw_core.module("kw-core-schema"));
        generated.addImport("dfl_host", self.kw_core.module("dfl_host"));
        return generated;
    }

    /// A check of this package's own schemas and zettel.lock.
    fn check(self: SchemaCompiler, name: []const u8, root: []const u8) *std.Build.Step.Run {
        const b = self.b;
        const run = self.compile(name);
        run.addArgs(&.{ "--check", "--cache=off", "--root", root });
        run.addDirectoryArg(b.addWriteFiles().addCopyDirectory(b.path("schema"), "schema", .{}));
        run.addArg("--import");
        run.addPrefixedDirectoryArg("kw-core-schema=", self.kw_core.namedLazyPath("schema-dir"));
        run.addArg("--zettel:lockfile");
        run.addFileArg(b.path("zettel.lock"));
        return run;
    }
};
