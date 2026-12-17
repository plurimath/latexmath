# frozen_string_literal: true

# On Windows (mingw) ext/<gem>_native/extconf.rb falls back to the
# pure-Ruby engine: its stub Makefile installs no extension, so skip the
# native compile task there rather than let rake-compiler copy a missing
# .so.
if RUBY_PLATFORM.include?("mingw")
  task :compile do
    warn "latexmath: skipping the Rust extension (the pure-Ruby engine is used on Windows)"
  end
else
  require "rb_sys/extensiontask"

  # Load gemspec directly if GEMSPEC constant is not defined
  gemspec = defined?(GEMSPEC) ? GEMSPEC : Gem::Specification.load("latexmath.gemspec")

  RbSys::ExtensionTask.new("latexmath_native", gemspec) do |ext|
    ext.lib_dir = "lib/latexmath"
  end
end
