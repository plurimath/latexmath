# frozen_string_literal: true

require_relative "../parser/parser_helper"

RSpec.describe "the KaTeX corpus stage vocabulary" do
  %i[ruby native].each do |engine|
    context "on #{engine}" do
      before { native_or_skip if engine == :native }

      tree_of = lambda do |input, decimal: "."|
        Latexmath::RawParser.parse(input, engine: engine, decimal: decimal).tree.to_s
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
        expect(tree_of.("a \\pod 3")).to include('"pod"')
      end

      it "reads the display fraction and binom commands with their own names" do
        %w[dfrac tfrac dbinom tbinom].each do |name|
          expect(tree_of.("\\#{name}{a}{b}")).to include(%("#{name}"))
        end
      end

      it "reads \\frac12 as two single-digit arguments" do
        tree = tree_of.("\\frac12")
        expect(tree).to include('"1"')
        expect(tree).to include('"2"')
      end

      it "reads the color wrappers with their own names" do
        expect(tree_of.("\\textcolor{blue}{x}")).to include('"textcolor"')
        expect(tree_of.("\\colorbox{blue}{x}")).to include('"colorbox"')
        expect(tree_of.("\\fcolorbox{blue}{red}{x}")).to include('"fcolorbox"')
      end

      it "reads the size and style fonts with their argument" do
        %w[tiny Huge LARGE normalsize scriptstyle textstyle scriptscriptstyle texttt textsf mathscr].each do |font|
          input = "\\#{font} x"
          expect(Latexmath.parse(input, engine: engine).expression.fonts).to eq(font)
        end
      end

      it "keeps \\bigcup and \\smallsetminus ahead of the size commands" do
        expect(tree_of.("\\bigcup x")).to include('"bigcup"')
        expect(tree_of.("\\smallsetminus x")).to include('"smallsetminus"')
      end

      it "reads the arrow accents as unary functions" do
        %w[overrightarrow overleftarrow underleftarrow underleftrightarrow].each do |name|
          input = "\\#{name}{AB}"
          expect(Latexmath.parse(input, engine: engine).expression.unary_functions.unary).to eq(name)
        end
      end

      it "reads the extensible arrows with their bracketed and braced arguments" do
        tree = tree_of.("\\xrightarrow[ab]{ABC}")
        expect(tree).to include('"xrightarrow"')
        expect(tree).to include("subscript:")
        expect(tree).to include("supscript:")
        expect(tree_of.("\\xrightarrow{}")).to include('"xrightarrow"')
        expect(tree_of.("\\xrightarrow{ABC}")).to include("supscript:")
      end

      it "reads \\cr and \\newline as row breaks" do
        expect(tree_of.("a \\cr b")).to include("\\cr")
        expect(tree_of.("a \\newline b")).to include("\\newline")
      end

      it "reads the added symbol spellings" do
        expect(tree_of.("\\lvert a \\rvert")).to include('"lvert"')
        expect(tree_of.("\\longrightarrow")).to include('"longrightarrow"')
        expect(tree_of.("\\updownarrow")).to include('"updownarrow"')
      end

      it "reads kern and hspace as spaces" do
        ["\\kern1em", "\\mkern 5mu", "\\hspace{2em}", "\\hspace*{2em}"].each do |kern|
          expect(tree_of.("a #{kern} b")).to include("space:")
        end
      end

      it "consumes \\nolimits and \\nobreak" do
        expect { Latexmath.parse("\\sum\\nolimits_2^3", engine: engine) }.not_to raise_error
        expect { Latexmath.parse("a \\nobreak b", engine: engine) }.not_to raise_error
      end

      it "reads \\operatorname with and without braces" do
        expect(Latexmath.parse("\\operatorname g", engine: engine).expression.symbols.value).to eq("g")
        expect(tree_of.("\\operatorname{asin} x")).to include('"asin"')
        expect(tree_of.("\\operatorname*{asin} x")).to include('"asin"')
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
