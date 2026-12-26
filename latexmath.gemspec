# frozen_string_literal: true

require_relative "lib/latexmath/version"

Gem::Specification.new do |spec|
  spec.name = "latexmath"
  spec.version = Latexmath::VERSION
  spec.authors = ["Ribose Inc."]
  spec.email = ["open.source@ribose.com"]

  spec.summary = "LaTeX math parser by Plurimath."
  spec.description = <<~DESCRIPTION
    LaTeX math parser that runs a compiled Parsanol grammar artifact and
    returns a typed LaTeX model declared with LutaML Model. The native
    engine is the latexmath-rs crate through a magnus extension; the
    pure-Ruby Parsanol engine serves when the extension is absent. Used
    by Plurimath.
  DESCRIPTION

  spec.homepage = "https://github.com/plurimath/latexmath"
  spec.license = "BSD-2-Clause"

  spec.required_ruby_version = Gem::Requirement.new(">= 3.2.0")

  spec.metadata["homepage_uri"] = spec.homepage
  spec.metadata["source_code_uri"] = "https://github.com/plurimath/latexmath"
  spec.metadata["changelog_uri"] = "https://github.com/plurimath/latexmath/blob/main/CHANGELOG.md"
  spec.metadata["rubygems_mfa_required"] = "true"

  # Only what the gem reads at run time, plus its documentation, the
  # extension the ruby-platform gem compiles on install, and the Rust
  # manifests that build pins.
  spec.files = Dir.chdir(File.expand_path(__dir__)) do
    Dir["lib/**/*.rb", "artifacts/**/*", "data/latex-symbols.json",
        "grammars/latex.wrappers.json", "model/**/*", "docs/**/*",
        "ext/latexmath_native/**/*", "Cargo.toml", "Cargo.lock",
        "README.adoc", "CHANGELOG.md", "LICENSE.md"]
      .reject { |f| File.directory?(f) }
      .reject { |f| f.include?("/target/") || f.start_with?("target/") }
  end

  # Rust extension
  spec.extensions = ["ext/latexmath_native/extconf.rb"]
  spec.require_paths = ["lib"]

  spec.add_dependency "htmlentities", "~> 4.3"
  spec.add_dependency "lutaml", "~> 0.12.48"
  spec.add_dependency "parsanol", "~> 1.7"
  # Required for the Rust extension
  spec.add_dependency "rb_sys", "~> 0.9.39"
end
