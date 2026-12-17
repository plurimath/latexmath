# frozen_string_literal: true

# The Rust extension targets the CRuby C API through rb_sys/magnus. On
# engines whose C-extension story cannot build it (TruffleRuby compiles C
# extensions through Sulong and cannot load magnus-produced cdylibs; JRuby
# has no C-extension support), when the pure-Ruby backend is requested
# explicitly, or when no Rust toolchain is installed, emit a no-op Makefile
# so the ruby-platform gem installs cleanly. Latexmath::Native already
# falls back to the pure-Ruby engine at runtime (Engine resolves :auto to
# :ruby when the extension is absent), so skipping the build here is
# sufficient.
# Windows (mingw): the magnus build links the engine crate's cdylib with
# the MSVC linker and fails against the mingw Ruby (LINK: cannot open
# input file 'pthread.lib'); the pure-Ruby engine serves on Windows
# until the native Windows build is supported.

if ENV["LATEXMATH_PURE_RUBY"] == "1" || ENV["LATEXMATH_NATIVE"] == "0" ||
   RUBY_ENGINE != "ruby" || RUBY_PLATFORM.include?("mingw") ||
   !system("cargo", "--version", out: File::NULL, err: File::NULL)
  # No mkmf yet (and not wanted on engines without a C toolchain): the
  # hand-written no-op Makefile is the whole contract.
  File.write("Makefile", <<~MAKEFILE)
    all:
    install:
    clean:
  MAKEFILE
  warn "latexmath: skipping the Rust extension (the pure-Ruby engine will be used)"
  exit 0
end

require "mkmf"
require "rb_sys/mkmf"

create_rust_makefile("latexmath/latexmath_native") do |r|
  # Create debug builds in dev, release in production
  r.profile = ENV.fetch("RB_SYS_CARGO_PROFILE", :dev).to_sym

  # Persist RubyInstaller's headers into Make's later Cargo subprocess.
  if RUBY_PLATFORM.include?("mingw") && ENV.key?("RI_DEVKIT") && ENV.key?("MSYSTEM_PREFIX")
    sysroot = ENV.fetch("RI_DEVKIT").tr("\\", "/") + ENV.fetch("MSYSTEM_PREFIX")
    # No FP16 header-guard defines: Clang 19+'s avx10 intrinsics headers
    # need the __m512h/__v8hf types declared in avx512fp16intrin.h, so
    # skipping that header with -D breaks bindgen; bindgen >= 0.69.3
    # handles the FP16 types itself (rust-bindgen#2667).
    r.env["BINDGEN_EXTRA_CLANG_ARGS"] = ENV.fetch("BINDGEN_EXTRA_CLANG_ARGS") do
      "--target=x86_64-pc-windows-gnu --sysroot=#{sysroot}"
    end
  end

  # cargo rustc builds dependency cdylibs verbatim, and latexmath ships
  # a cdylib crate-type (the wasm tier). On macOS every dylib in the
  # build resolves ruby symbols from the host process at load time, so
  # every link must tolerate undefined symbols. (extconf runs as a
  # subprocess, so this must be baked into the Makefile — env changes
  # here would not survive it.)
  r.extra_rustflags = %w[-C link-arg=-Wl,-undefined,dynamic_lookup] if RbConfig::CONFIG["host_os"].include?("darwin")

  # Enable stable API compiled fallback for ruby-head and older Ruby versions
  r.use_stable_api_compiled_fallback = true

  # Force install rust toolchain if needed (can also set RB_SYS_FORCE_INSTALL_RUST_TOOLCHAIN=true)
  r.force_install_rust_toolchain = false
end
