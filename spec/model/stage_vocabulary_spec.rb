# frozen_string_literal: true

require_relative "../parser/parser_helper"

RSpec.describe "the KaTeX corpus stage vocabulary" do
  %i[ruby native].each do |engine|
    context "on #{engine}" do
      before { native_or_skip if engine == :native }

      tree_of = lambda do |input, decimal: "."|
        Latexmath::RawParser.parse(input, engine: engine, decimal: decimal).tree
      end

      # True when the raw tree (Hash/Array/Slice form) carries the capture
      # key anywhere; independent of any Hash#inspect formatting.
      has_key = lambda do |node, wanted|
        case node
        when Hash then node.any? { |k, v| k.to_s == wanted.to_s || has_key.(v, wanted) }
        when Array then node.any? { |v| has_key.(v, wanted) }
        else false
        end
      end

      it "reads the added environments, longest name first" do
        %w[aligned alignedat gather gathered equation rcases].each do |env|
          input = "\\begin{#{env}} x \\end{#{env}}"
          expect { Latexmath.parse(input, engine: engine) }.not_to raise_error
          expect(Latexmath.parse(input, engine: engine).expression.environment.environment.literal).to eq(env)
        end
        # a name that prefixes a longer one keeps reading as itself
        expect(Latexmath.parse("\\begin{align} x \\end{align}", engine: engine)
          .expression.environment.environment.literal).to eq("align")
        expect(Latexmath.parse("\\begin{gather} x \\end{gather}", engine: engine)
          .expression.environment.environment.literal).to eq("gather")
      end

      it "reads \\pod with its own name" do
        expect(has_key.(tree_of.("a \\pod 3"), :binary)).to be(true)
        expect(tree_of.("a \\pod 3").to_s).not_to be_empty
      end

      it "reads the display fraction and binom commands with their own names" do
        %w[dfrac tfrac dbinom tbinom].each do |name|
          document = Latexmath.parse("\\#{name}{a}{b}", engine: engine)
          expect(document.expression.binary.binary.literal).to eq(name)
        end
      end

      it "reads \\frac12 as two single-digit arguments" do
        binary = Latexmath.parse("\\frac12", engine: engine).expression.binary
        expect(binary.first_value.number).to eq("1")
        expect(binary.second_value.number).to eq("2")
      end

      it "reads the color wrappers with their own names" do
        expect(Latexmath.parse("\\textcolor{blue}{x}", engine: engine).expression.binary.binary.literal).to eq("textcolor")
        expect(Latexmath.parse("\\colorbox{blue}{x}", engine: engine).expression.binary.binary.literal).to eq("colorbox")
        expect(Latexmath.parse("\\fcolorbox{blue}{red}{x}", engine: engine).expression.binary.binary.literal)
          .to eq("fcolorbox")
      end

      it "reads the size and style fonts with their argument" do
        %w[tiny Huge LARGE normalsize scriptstyle textstyle scriptscriptstyle texttt textsf mathscr].each do |font|
          input = "\\#{font} x"
          expect(Latexmath.parse(input, engine: engine).expression.fonts).to eq(font)
        end
      end

      it "keeps \\bigcup and \\smallsetminus ahead of the size commands" do
        expect(model_data(Latexmath.parse("\\bigcup x", engine: engine).expression).to_s).to include('"bigcup"')
        expect(model_data(Latexmath.parse("\\smallsetminus x", engine: engine).expression).to_s).to include('"smallsetminus"')
      end

      it "reads the arrow accents as unary functions" do
        %w[overrightarrow overleftarrow underleftarrow underleftrightarrow].each do |name|
          input = "\\#{name}{AB}"
          expect(Latexmath.parse(input, engine: engine).expression.unary_functions.unary).to eq(name)
        end
      end

      it "reads the extensible arrows with their bracketed and braced arguments" do
        tree = tree_of.("\\xrightarrow[ab]{ABC}")
        expect(has_key.(tree, :symbols)).to be(true)
        expect(has_key.(tree, :subscript)).to be(true)
        expect(has_key.(tree, :supscript)).to be(true)
        expect(has_key.(tree_of.("\\xrightarrow{}"), :symbols)).to be(true)
        expect(has_key.(tree_of.("\\xrightarrow{ABC}"), :supscript)).to be(true)
      end

      it "reads \\cr and \\newline as row breaks" do
        # both share the \\\\ capture, which the configuration renames to
        # row_break at the raw-tree boundary
        expect(has_key.(tree_of.("a \\cr b"), "\\\\")).to be(true)
        expect(has_key.(tree_of.("a \\newline b"), "\\\\")).to be(true)
      end

      it "reads the added symbol spellings" do
        expect(model_data(Latexmath.parse("\\lvert a \\rvert", engine: engine).expression).to_s).to include('"lvert"')
        expect(Latexmath.parse("\\longrightarrow", engine: engine).expression.symbols.value).not_to be_nil
        expect(Latexmath.parse("\\updownarrow", engine: engine).expression.symbols.value).not_to be_nil
      end

      it "reads kern and hspace as spaces" do
        ["\\kern1em", "\\mkern 5mu", "\\hspace{2em}", "\\hspace*{2em}"].each do |kern|
          expect(has_key.(tree_of.("a #{kern} b"), :space)).to be(true)
        end
      end

      it "consumes \\nolimits and \\nobreak" do
        expect { Latexmath.parse("\\sum\\nolimits_2^3", engine: engine) }.not_to raise_error
        expect { Latexmath.parse("a \\nobreak b", engine: engine) }.not_to raise_error
      end

      it "reads \\operatorname with and without braces" do
        expect(Latexmath.parse("\\operatorname g", engine: engine).expression.symbols.value).to eq("g")
        expect(Latexmath.parse("\\operatorname{asin}", engine: engine).expression.symbols.value).to eq("asin")
        expect(Latexmath.parse("\\operatorname*{asin}", engine: engine).expression.symbols.value).to eq("asin")
      end

      it "reads \\smash with and without its bracket argument" do
        expect(Latexmath.parse("\\smash{2}", engine: engine).expression.fonts).to eq("smash")
        expect(Latexmath.parse("\\smash[b]{2}", engine: engine).expression.fonts).to eq("smash")
      end

      it "reads {a \\atop b} like {a \\over b}" do
        expect(Latexmath.parse("{1 \\atop 2}", engine: engine).expression.over).not_to be_nil
      end

      it "reads the wrapper commands through their argument" do
        %w[mathop mathbin mathrel llap rlap clap raisebox reflectbox tag].each do |name|
          input = "\\#{name}{x}"
          expect(Latexmath.parse(input, engine: engine).expression.fonts).to eq(name)
        end
      end
    end
  end
end
