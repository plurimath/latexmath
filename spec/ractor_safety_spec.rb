# frozen_string_literal: true

require_relative "spec_helper"
require "latexmath"

RSpec.describe "Ractor safety" do
  def ractor_value(ractor)
    ractor.respond_to?(:value) ? ractor.value : ractor.take
  end

  before do
    skip "Ractor is required" unless defined?(Ractor) && Ractor.respond_to?(:new)
  end

  it "parses with the Ruby and native engines in a worker Ractor" do
    input = '\frac{a}{b} + \alpha'
    expected = Latexmath.parse(input, engine: :ruby)
    expected_symbol = Latexmath::Symbols.lookup("alpha").value
    # Warm constants that the worker does not autoload on Ruby < 3.4.
    Latexmath::SourceMap.call(input)
    Latexmath.native_available?

    actual = ractor_value(Ractor.new(input) do |text|
      ruby_doc = Latexmath.parse(text, engine: :ruby)
      native_doc = if Latexmath.native_available?
                     Latexmath.parse(text, engine: :native)
                   end
      [
        ruby_doc.class.name,
        ruby_doc.decimal,
        ruby_doc.expression.class.name,
        native_doc&.class&.name,
        native_doc&.decimal,
        native_doc&.expression&.class&.name,
        Latexmath.native_available?,
        Latexmath::Symbols.lookup("alpha").value,
        Latexmath::Preprocessor.call(text),
        Latexmath::SourceMap.call(text).first,
      ]
    end)

    expect(actual[0, 3]).to eq(
      [expected.class.name, expected.decimal, expected.expression.class.name],
    )
    if actual[6]
      expect(actual[3, 3]).to eq(actual[0, 3])
    end
    expect(actual[7]).to eq(expected_symbol)
  end

  it "scopes Context.with and restores the previous context" do
    other = Latexmath::Context.new
    scoped = Latexmath::Context.with(other) { Latexmath::Context.current }

    expect([scoped, Latexmath::Context.current])
      .to eq([other, Latexmath::Context.default])
  end

  it "keeps thread-local state to the Context's own scope" do
    Latexmath.parse("x", engine: :ruby)

    expect(Thread.current.keys.grep(/latexmath/)).to be_empty
  end
end
