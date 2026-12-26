# frozen_string_literal: true

# The cross-gem train's engine guard (the logifos-ruby#20 pattern,
# single-tier here): every platform gem carries the magnus extension for
# each supported Ruby, on every platform the matrix builds — not only the
# ones the smoke jobs install. The source gem compiles the extension on
# install and the x64-mingw32 stub is lib-only by design; neither carries
# an engine.

require "rubygems/package"

RUBY_VERSIONS = %w[3.2 3.3 3.4 4.0 4.1].freeze
ENGINELESS = %w[ruby x64-mingw32].freeze
# Windows ARM64 has no Ruby 3.2 or 3.3 build: rake-compiler finds no rbconfig
# for them and builds the extension for 3.4 and 4.0 alone.
# The mingw gems
# carry no Ruby 4.1 binary: Ruby 4.1 makes rb_len_t 64-bit on 64-bit Windows
# (NEWS Feature #22400) and magnus 0.9 does not compile against that ABI —
# Ruby 4.1 on Windows runs the pure-Ruby engine.
EXTENSION_VERSIONS = {
  "aarch64-mingw-ucrt" => %w[3.4 4.0],
  "x64-mingw-ucrt" => %w[3.2 3.3 3.4 4.0],
}.freeze
# The extension takes the Ruby build's DLEXT (so on Linux and mingw, bundle
# on darwin).
EXTENSION = {
  "linux" => "so",
  "darwin" => "bundle",
  "mingw" => "so",
}.freeze

gems = ARGV.flat_map do |pattern|
  File.directory?(pattern) ? Dir.glob(File.join(pattern, "*.gem")) : Dir.glob(pattern)
end
abort "guard: no gem matches #{ARGV.join(' ')}" if gems.empty?

failures = gems.flat_map do |gem|
  spec = Gem::Package.new(gem).spec
  platform = spec.platform.to_s
  next [] if ENGINELESS.include?(platform)

  dlext = EXTENSION.find { |name, _| platform.include?(name) }&.last
  abort "guard: #{File.basename(gem)} has an unknown platform #{platform}" unless dlext

  versions = EXTENSION_VERSIONS.fetch(platform, RUBY_VERSIONS)
  expected = versions.map { |version| "lib/latexmath/#{version}/latexmath_native.#{dlext}" }
  missing = expected.reject { |path| spec.files.include?(path) }
  if missing.empty?
    puts "guard: #{File.basename(gem)} carries latexmath_native.#{dlext} for Ruby #{versions.join(', ')}"
    next []
  end

  carried = spec.files.grep(/latexmath_native/).join(" ")
  ["#{File.basename(gem)}: missing #{missing.join(', ')}; carried: #{carried}"]
end

abort "guard:\n#{failures.join("\n")}" unless failures.empty?
