# frozen_string_literal: true

# The installed-gem smoke (the release train's per-platform job): the
# bundled engine loads without setup, negotiates, parses on the native
# engine, refuses with the caller offset, and the pure-Ruby engine
# agrees — the two engines must give the same answer everywhere.

require "latexmath"

abort "smoke: the native extension is not available" unless Latexmath::Native.available?
abort "smoke: the engine version is missing" if Latexmath::Native.engine_version.to_s.empty?
abort "smoke: abi mismatch" unless Latexmath::Native.abi_version == 1

parsed = Latexmath.parse('\frac{1+x}{2}', engine: :native)
abort "smoke: the native engine produced no formula" if parsed.expression.nil?
abort "smoke: the native engine did not run" unless Latexmath.last_engine == :native

ruby = Latexmath::RawParser.parse('\frac{1+x}{2}', engine: :ruby)
native = Latexmath::RawParser.parse('\frac{1+x}{2}', engine: :native)
abort "smoke: the engines disagree on the model" unless ruby.model == native.model
abort "smoke: the engines disagree on the tree" unless ruby.tree.inspect == native.tree.inspect

begin
  Latexmath.parse("a}b", engine: :native)
  abort "smoke: a}b must refuse"
rescue Latexmath::ParseError => e
  abort "smoke: the refusal lost its offset" if e.byte_offset != 1
end

puts "latexmath smoke: engine #{Latexmath::Native.engine_version} loaded, parsed, agreed"
