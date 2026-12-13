# frozen_string_literal: true

require_relative "parser_helper"

RSpec.describe "Latexmath native recursion limit" do
  before do
    skip "native extension unavailable" unless Latexmath::Native.available?
    allow(Latexmath::Native).to receive(:envelope).and_return(
      "error" => { "category" => "recursion_limit", "depth" => 1001, "max_depth" => 1000,
                   "message" => "Recursion limit exceeded: depth 1001 exceeds limit of 1000",
                   "byte_offset" => nil, "grammar_byte_offset" => nil,
                   "offset_source" => "preprocessed_input" },
    )
  end

  it "reruns on the Ruby engine under engine: :auto" do
    Latexmath.parse("x", engine: :auto)
    expect(Latexmath.last_engine).to eq(:ruby)
  end

  it "raises NestingTooDeep under engine: :native" do
    expect { Latexmath.parse("x", engine: :native) }
      .to raise_error(Latexmath::NestingTooDeep, /recursion limit/)
  end

  it "leaves engine: :ruby untouched" do
    Latexmath.parse("x", engine: :ruby)
    expect(Latexmath.last_engine).to eq(:ruby)
  end
end
