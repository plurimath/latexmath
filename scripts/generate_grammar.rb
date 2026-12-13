# frozen_string_literal: true

# Plurimath's LaTeX grammar (Parsanol Ruby DSL) -> grammars/latex.parg
#
# Usage:
#   ruby scripts/generate_grammar.rb            write grammars/latex.parg from
#                                               data/latex-atoms.json
#   ruby scripts/generate_grammar.rb --check    exit 1 if grammars/latex.parg
#                                               differs from a fresh generation
#   BUNDLE_GEMFILE=<oracle>/.latexmath-oracle/Gemfile \
#     bundle exec ruby scripts/generate_grammar.rb --export --oracle <oracle> [--check]
#                                               export data/latex-atoms.json
#                                               again from the pinned Plurimath
#                                               checkout, then generate (with
#                                               --check: compare both files)
#
# Two phases, as in plurimath/amath:
#
#   export    the one-time provenance step. It needs the pinned Plurimath
#             checkout (scripts/oracle/pins.yml) and its locked bundle
#             (scripts/oracle/setup.rb). For each decimal marker Plurimath
#             supports, a forked child sets a locale with that marker, builds
#             Plurimath::Latex::Parse.new.root and walks the atom graph: every
#             Entity becomes a rule, every other atom is transcribed inline. A
#             fork per marker is required: the legacy grammar caches atoms in
#             class variables (@@expression, @@new_hash), so a second Parse in
#             the same process reuses the first one's atoms and marker. Rules
#             whose graph is the same under every marker are stored once; the
#             others are stored per marker.
#   generate  stdlib only, and a pure function of data/latex-atoms.json (no
#             timestamps, no hash-order dependence). The build and the gem never
#             load Plurimath.

require "digest"
require "json"
require "open3"
require "optparse"
require_relative "normalize_shapes"

ROOT = File.expand_path("..", __dir__)
DATA = File.join(ROOT, "data/latex-atoms.json")
OUT = File.join(ROOT, "grammars/latex.parg")
# The wrappers the shape normalization added (scripts/normalize_shapes.rb),
# read by the unwrap of the raw-tree boundary and by the model generator.
WRAPPERS_OUT = File.join(ROOT, "grammars/latex.wrappers.json")
NORMALIZED_OUT = File.join(ROOT, "grammars/latex.normalized-rules.json")
FORMAT = "latexmath-atoms/v1"

# Decimal marker -> entry name (and rule suffix). A marker without a name
# stops the export.
MARKER_NAMES = { "." => "dot", "," => "comma", "\u066B" => "arabic" }.freeze

# The capture that carries the tree through the declared bindings, and the
# binding target the typed model is built from.
TREE_CAPTURE = "latex_tree"
MODEL = "model"

module Export
  module_function

  def run(oracle)
    require_relative "oracle/lib/latexmath_oracle/oracle_env"
    env = LatexmathOracle::OracleEnv.new(oracle)
    env.verify!
    $LOAD_PATH.unshift(File.join(env.checkout, "lib"))
    require "plurimath"

    graphs = markers.map { |marker, locale| capture(marker, locale) }
    names = graphs.map { |g| g["rules"].map(&:first) }
    abort "rule order differs between markers: #{names.map(&:size)}" unless names.uniq.size == 1

    rules = names.first.map do |name|
      exprs = graphs.to_h { |g| [g["name"], g["rules"].assoc(name).last] }
      [name, exprs.values.uniq.size == 1 ? { "*" => exprs.values.first } : exprs]
    end
    roots = graphs.map { |g| g["root"] }.uniq
    abort "roots differ between markers: #{roots.inspect}" unless roots.size == 1

    {
      "format" => FORMAT,
      "oracle" => {
        "repository" => env.pins.dig("plurimath", "repository"),
        "commit" => env.commit,
        "lib_tree" => git(env.checkout, "rev-parse", "#{env.commit}:lib"),
        "ruby" => RUBY_VERSION,
        "parsanol" => Gem.loaded_specs.fetch("parsanol").version.to_s,
        "latex_sources" => env.pins.dig("plurimath", "latex_sources").keys.to_h do |file|
          [file, "sha256:#{Digest::SHA256.file(File.join(env.checkout, file)).hexdigest}"]
        end,
      },
      "root" => roots.first,
      "markers" => graphs.map { |g| g.slice("name", "decimal", "locale", "encoded", "atoms") },
      "rules" => rules,
    }
  end

  def git(dir, *args)
    out, status = Open3.capture2("git", "-C", dir, *args)
    abort "git #{args.join(' ')} failed in #{dir}" unless status.success?
    out.strip
  end

  # [marker, locale] pairs: the default marker (no locale) first, then every
  # other marker of SupportedLocales::LOCALES with the first locale using it.
  def markers
    list = [[Plurimath::Configuration::DEFAULT_DECIMAL, nil]]
    Plurimath::Formatter::SupportedLocales::LOCALES.each do |locale, symbols|
      decimal = symbols[:decimal]
      list << [decimal, locale.to_s] unless decimal.nil? || list.any? { |m, _| m == decimal }
    end
    list.each { |m, _| abort "decimal marker #{m.inspect} has no entry name" unless MARKER_NAMES.key?(m) }
    list
  end

  def capture(marker, locale)
    reader, writer = IO.pipe
    pid = fork do
      reader.close
      Plurimath.configuration.locale = locale&.to_sym
      unless Plurimath.configuration.decimal == marker
        abort "locale #{locale.inspect} gives decimal #{Plurimath.configuration.decimal.inspect}"
      end
      walker = Walker.new
      root = walker.ref(Plurimath::Latex::Parse.new.root)
      writer.write(JSON.generate(
                     "name" => MARKER_NAMES.fetch(marker), "decimal" => marker, "locale" => locale,
                     "encoded" => Plurimath::Utility.string_to_html_entity(marker.dup),
                     "atoms" => walker.count, "root" => root.last, "rules" => walker.rules,
                   ))
      writer.close
      exit!(0)
    end
    writer.close
    payload = reader.read
    _, status = Process.waitpid2(pid)
    abort "export child for #{marker.inspect} failed (#{status.inspect})" unless status.success? && !payload.empty?
    JSON.parse(payload)
  end

  # Transcribes the live atom graph. Entities become named rules (in first-
  # visit pre-order); every other atom is written inline, so a shared
  # non-Entity atom is written once per use.
  class Walker
    attr_reader :count

    def initialize
      @rules = {}
      @ids = {}
      @count = 0
      @seen = {}
    end

    def rules = @rules.to_a

    def ref(entity)
      name = entity.name.to_s
      if (id = @ids[name])
        abort "two Entity atoms are named #{name}" unless id == entity.object_id
        return ["ref", name]
      end
      @ids[name] = entity.object_id
      @rules[name] = nil
      @rules[name] = expr(entity.parslet)
      ["ref", name]
    end

    def expr(atom)
      unless @seen[atom.object_id]
        @seen[atom.object_id] = atom
        @count += 1
      end
      case atom
      when Parsanol::Atoms::Entity then ref(atom)
      when Parsanol::Atoms::Str then ["str", atom.str]
      when Parsanol::Atoms::Re then ["re", atom.match]
      when Parsanol::Atoms::Sequence then ["seq", *atom.parslets.map { |a| expr(a) }]
      when Parsanol::Atoms::Alternative then ["alt", *atom.alternatives.map { |a| expr(a) }]
      when Parsanol::Atoms::Repetition then ["rep", atom.min, atom.max, atom.result_tag.to_s, expr(atom.parslet)]
      when Parsanol::Atoms::Named then ["as", atom.name.to_s, expr(atom.parslet)]
      when Parsanol::Atoms::Lookahead then ["look", atom.positive, expr(atom.bound_parslet)]
      else abort "atom #{atom.class} has no PARG transcription"
      end
    end
  end

  # One rule per line keeps the data file diffable.
  def dump(data)
    head = data.except("rules")
    lines = data["rules"].map { |rule| "    #{JSON.generate(rule)}" }
    "#{JSON.pretty_generate(head).delete_suffix("\n}")},\n  \"rules\": [\n#{lines.join(",\n")}\n  ]\n}\n"
  end
end

# Capture-shape normalization of the exported graph (option F): the rules of
# scripts/normalize_shapes.rb (N1-N7), plus one LaTeX rule, run per decimal
# marker.
#
#   N8 catalog text   the text of a capture the legacy transform looks up
#                     in the symbol table (CATALOG_CAPTURES) becomes
#                     `(x) as spelling`, so the model holds a MathSymbol
#   N9 empty list     a capture of text that legacy writes as [] when the
#                     text is empty (a repetition of min 0 at the top of
#                     the capture) holds `""` instead: `*x` becomes
#                     `*x &*x` (same language; a sequence folds the empty
#                     repetition to ""), and the capture's text is
#                     wrapped `(x) as text_list` (or is the spelling of N8),
#                     whose empty text unwraps to []
#   N10 list site     a capture that holds a node at some sites and a list
#                     at others holds `(x) as items` at the list sites
#   N11 named option  `[x] as c` (legacy nil when x is absent) becomes
#                     `(x / "" as absent) as c`; absent unwraps to nil
#
# The export writes nodes as tuples (["as", name, expr], ["rep", min, max,
# tag, expr], ...); ShapeNormalizer reads hash nodes ({"as" => name, "of" =>
# expr}, {"rep" => expr, "min" => ...}). Normalization only adds captures
# and spells repetitions differently, so the accepted language is
# unchanged. A rule the export stores once for every marker must normalize
# the same under each marker.
module Shapes
  # Legacy captures whose text the transform resolves through the symbol
  # table (scripts/export_symbols.rb).
  CATALOG_CAPTURES = %w[symbols unicode_symbols].freeze
  SPELLING = "spelling"
  TEXT_LIST = "text_list"
  ITEMS = "items"
  ABSENT = "absent"
  # Wrappers added here, by unwrap kind (see ShapeNormalizer::WRAPPERS):
  #   text_list  the text; empty text is the legacy [] (named, nothing matched)
  #   items      the list, as legacy produced it ([] stays [])
  #   nil        legacy produced nil
  WRAPPERS = { SPELLING => "text_list", TEXT_LIST => "text_list", ITEMS => "items", ABSENT => "nil" }.freeze

  module_function

  # N9, N10, N11, then N8 on a graph of hash nodes (name => node).
  # Returns [graph, {rule => sites rewritten}].
  def prepare(graph)
    @counts = Hash.new(0)
    graph = empty_lists(graph)
    graph = list_sites(graph)
    graph = graph.transform_values { |node| named_options(node) }
    [graph.transform_values { |node| spelling(node) }, @counts]
  end

  def count(rule) = @counts[rule] += 1

  # Rewrites every capture node of +graph+ with the block (inner first).
  def each_capture(node, &block)
    key = node.keys.first
    case key
    when "seq", "alt" then { key => node[key].map { |n| each_capture(n, &block) } }
    when "rep" then node.merge("rep" => each_capture(node["rep"], &block))
    when "look" then node.merge("look" => each_capture(node["look"], &block))
    when "as" then yield({ "as" => node["as"], "of" => each_capture(node["of"], &block) })
    else node
    end
  end

  # N10.
  def list_sites(graph)
    norm = ShapeNormalizer.new(graph)
    caps = norm.solve
    mixed = caps.select { |_, s| s.solid.include?(:hash) && s.solid.include?(:array) }.keys
    graph.transform_values do |node|
      each_capture(node) do |cap|
        next cap unless mixed.include?(cap["as"]) && norm.shape(cap["of"], true).solid == Set[:array]

        count("N10 list site")
        { "as" => cap["as"], "of" => { "as" => ITEMS, "of" => cap["of"] } }
      end
    end
  end

  # N11.
  def named_options(node)
    each_capture(node) do |cap|
      inner = cap["of"]
      next cap unless inner.key?("rep") && inner["tag"] == "maybe"

      count("N11 named option")
      { "as" => cap["as"], "of" => { "alt" => [inner["rep"], { "as" => ABSENT, "of" => { "str" => "" } }] } }
    end
  end

  # N9: every capture site whose value is text, or [] when empty.
  def empty_lists(graph)
    norm = ShapeNormalizer.new(graph)
    norm.solve
    fixed_rules = {}
    rewrite = lambda do |node|
      key = node.keys.first
      case key
      when "seq", "alt" then { key => node[key].map { |n| rewrite.call(n) } }
      when "rep" then node.merge("rep" => rewrite.call(node["rep"]))
      when "look" then node.merge("look" => rewrite.call(node["look"]))
      when "as"
        inner = node["of"]
        if norm.shape(inner, true).solid.include?(:array) && norm.shape(inner, false).solid.subset?(Set[:string])
          count("N9 empty list")
          inner = non_empty_list(inner, graph, fixed_rules, node["as"])
          inner = { "as" => TEXT_LIST, "of" => inner } unless CATALOG_CAPTURES.include?(node["as"])
        else
          inner = rewrite.call(inner)
        end
        { "as" => node["as"], "of" => inner }
      else node
      end
    end
    out = graph.transform_values { |node| rewrite.call(node) }
    fixed_rules.each { |name, body| out[name] = body }
    out
  end

  # +node+ (or the rule it names, rewritten in place for every call site)
  # with its top-level min-0 repetition written `*x &*x`.
  def non_empty_list(node, graph, fixed_rules, capture)
    if node.key?("ref")
      name = node["ref"]
      fixed_rules[name] ||= non_empty_list(graph.fetch(name), graph, fixed_rules, capture)
      return node
    end
    if node.key?("rep") && node["tag"] != "maybe" && node["min"].zero?
      return { "seq" => [node, { "look" => node, "positive" => true }] }
    end
    if node.key?("alt") && (last = node["alt"].last).key?("rep") && last["tag"] != "maybe" && last["min"].zero?
      return { "alt" => [*node["alt"][0..-2], { "seq" => [last, { "look" => last, "positive" => true }] }] }
    end

    abort "N9: cannot write the empty list of #{capture} as text: #{JSON.generate(node)[0, 200]}"
  end

  def to_node(expr)
    case expr.first
    when "ref" then { "ref" => expr[1] }
    when "str" then { "str" => expr[1] }
    when "re" then { "re" => expr[1] }
    when "seq", "alt" then { expr.first => expr.drop(1).map { |e| to_node(e) } }
    when "rep" then { "rep" => to_node(expr[4]), "min" => expr[1], "max" => expr[2], "tag" => expr[3] }
    when "as" then { "as" => expr[1], "of" => to_node(expr[2]) }
    when "look" then { "look" => to_node(expr[2]), "positive" => expr[1] }
    else abort "unknown IR node #{expr.first}"
    end
  end

  def to_tuple(node)
    key = node.keys.first
    case key
    when "ref", "str", "re" then [key, node[key]]
    when "seq", "alt" then [key, *node[key].map { |n| to_tuple(n) }]
    when "rep" then ["rep", node.fetch("min"), node.fetch("max"), node.fetch("tag"), to_tuple(node["rep"])]
    when "as" then ["as", node["as"], to_tuple(node["of"])]
    when "look" then ["look", node.fetch("positive"), to_tuple(node["look"])]
    else abort "unknown grammar node #{key}"
    end
  end

  # N8 on a hash node.
  def spelling(node)
    key = node.keys.first
    case key
    when "seq", "alt" then { key => node[key].map { |n| spelling(n) } }
    when "rep" then node.merge("rep" => spelling(node["rep"]))
    when "look" then node.merge("look" => spelling(node["look"]))
    when "as"
      inner = spelling(node["of"])
      if CATALOG_CAPTURES.include?(node["as"])
        count("N8 catalog text")
        inner = { "as" => SPELLING, "of" => inner }
      end
      { "as" => node["as"], "of" => inner }
    else node
    end
  end

  # +rules+ (name => {"*" | marker => tuple}) normalized: [rules in the same
  # form, the dot marker's normalizer]. Aborts unless every marker gives the
  # same wrappers and rule counts, and every shared rule the same graph.
  def normalize(rules, markers)
    runs = markers.to_h do |m|
      graph, counts = prepare(rules.to_h { |name, exprs| [name, to_node(exprs[m] || exprs.fetch("*"))] })
      norm = ShapeNormalizer.new(graph).run
      counts.each { |rule, n| norm.counts[rule] += n }
      clash = norm.collisions
      abort "normalization leaves wrapper collisions under #{m}: #{clash.join('; ')}" unless clash.empty?
      [m, norm]
    end
    first = runs.fetch(markers.first)
    runs.each do |m, norm|
      next if norm.wrapper_list == first.wrapper_list && norm.counts == first.counts

      abort "normalization differs between markers #{markers.first} and #{m}"
    end
    out = rules.to_h do |name, exprs|
      per = markers.to_h { |m| [m, to_tuple(runs[m].rules.fetch(name))] }
      if exprs.key?("*")
        abort "shared rule #{name} normalizes differently per marker" unless per.values.uniq.size == 1
        [name, { "*" => per.values.first }]
      else
        [name, per]
      end
    end
    [out, first]
  end
end

class Generator
  # Parslet regexp -> PARG character class. The native engine runs these
  # through Rust's regex crate, so the sets below are the ones it matches.
  # A pattern missing here stops generation.
  CLASSES = {
    "[0-9]" => [nil, "%x30-39"],
    "[0-7]" => [nil, "%x30-37"],
    "[01]" => [nil, "%x30-31"],
    " " => [nil, "%x20"],
    "." => ["any_char", "%x00-10FFFF"],
    "[0-9a-fA-F]" => ["hex_digit", "%x30-39 / %x41-46 / %x61-66"],
    "[a-zA-Z]" => ["ascii_letter", "%x41-5A / %x61-7A"],
    "[^}]" => ["not_rbrace", "%x00-7C / %x7E-10FFFF"],
    "(?-mix:\\s)" => ["white_space",
                      "%x09-0D / %x20 / %x85 / %xA0 / %x1680 / %x2000-200A / %x2028-2029 / %x202F / %x205F / %x3000"],
  }.freeze

  # Capture names PARG cannot spell (`as` takes an identifier). The runtime
  # renames them back (Latexmath::Configuration::CAPTURE_RENAMES).
  CAPTURE_RENAMES = { "\\\\" => "row_break" }.freeze

  KEYWORDS = %w[grammar as alt from_table column bindings render derive preprocess entry table_lookup
                custom state set switch skip until atomic capture use glue resync].freeze

  # Rule-splitting limits (see the header notes). Splitting only moves
  # branches into rules of their own: an Entity wrapper and the
  # associativity of PEG choice leave every tree unchanged.
  HOIST = 32   # an inline (non-rule-level) alternative longer than this becomes a rule
  CHUNK = 16   # a rule-level alternative longer than this becomes a tree of rules
  MIN_RUN = 4  # shortest run of marker-independent branches shared across markers

  def initialize(data_bytes)
    @data_bytes = data_bytes
    @data = JSON.parse(data_bytes)
    abort "unsupported data format #{@data['format']}" unless @data["format"] == FORMAT
    @markers = @data["markers"].map { |m| m["name"] }
    @rules, @normalizer = Shapes.normalize(with_boxed(with_corpus_vocabulary(@data["rules"].to_h)), @markers)
    @specialised = specialised_rules.to_h { |n| [n, true] }
    @plurimath_specialised = @specialised.keys
    @defined = {}
    @counters = Hash.new(0)
    @helpers = {}
    check_names!
  end

  attr_reader :normalizer

  def root = @data.fetch("root")

  def generate
    body = @rules.flat_map { |name, exprs| define(name, exprs) }
    helpers = @helpers.sort.map { |name, (src, rhs)| "  # match(#{src.inspect})\n  #{name} = #{rhs}" }
    out = [header, "", 'grammar Latex version "0.1.0" {', *body, "",
           "  # ---- character classes (no Plurimath rule of their own) ----", *helpers, "",
           "  # ---- the tree capture each entry starts from ----", *tree_rules, "}", "",
           *entries, "", *bindings].join("\n")
    bad = out.each_line.with_index(1).reject { |l, _| l.ascii_only? }.map(&:last)
    abort "generated grammar is not pure ASCII (lines #{bad.first(5).join(', ')})" unless bad.empty?
    "#{out}\n"
  end

  private

  # Add stage-owned syntax without rewriting the exported legacy oracle.
  # The existing unary node records both the command and its argument;
  # consumers interpret unary "boxed" as a box enclosure. Require braces
  # so a command prefix or a following expression cannot become its body.
  def with_boxed(rules)
    boxed = ["as", "unary_functions", ["seq",
      ["ref", "slash"], ["as", "unary", ["str", "boxed"]],
      ["as", "first_value", ["seq", ["str", "{"],
        ["as", "expression", ["rep", 0, 1, "maybe", ["ref", "expression"]]],
        ["str", "}"]]]]]
    # The legacy binary-function script operand is a whole sequence. For
    # boxes, consume each script as one argument before that alternative
    # can absorb the other script into it. Reuse the existing PowerBase
    # node, keeping scripts inside braces within their own argument.
    subscript = [["ref", "base"], ["as", "subscript", ["ref", "intermediate_exp"]]]
    supscript = [["ref", "power"], ["as", "supscript", ["ref", "intermediate_exp"]]]
    scripts = [subscript + supscript, supscript + subscript].map do |parts|
      ["as", "power_base", ["seq", boxed, *parts]]
    end
    rules.merge(
      "binary_functions" => rules.fetch("binary_functions").transform_values do |expr|
        ["alt", boxed, *expr.drop(1)]
      end,
      "sequence" => rules.fetch("sequence").transform_values do |expr|
        ["alt", *scripts, *expr.drop(1)]
      end,
    )
  end

  def tree_rule(marker) = "#{TREE_CAPTURE}__#{marker}"

  # ---- stage vocabulary for the KaTeX screenshotter corpus (plurimath-rs#65) ----
  #
  # Same contract as with_boxed: the exported legacy oracle in
  # data/latex-atoms.json is never rewritten, and every alternative here is
  # additive, so the tree of any source the grammar already read is
  # unchanged. Like the legacy vocabulary, command alternatives carry no
  # letter lookahead (the preprocessing strips the spaces that delimit a
  # command name, so \Huge x arrives as \Hugex); spellings that extend a
  # stage name (\bigcup vs \big, \slash vs \sl) are repeated ahead of the
  # stage alternatives, longest first. The command names flow to Plurimath's
  # LaTeX mapper, which resolves the ones that stand for an existing class
  # (dfrac -> frac, pod -> mod, bcancel -> cancel, ...) and passes the
  # wrapper commands through to their argument.
  EXTRA_ENVIRONMENTS = %w[aligned alignedat gather gathered equation rcases CD smallmatrix subarray].freeze
  # The amscd arrows between CD cells: the plain forms read as symbols, the
  # labelled forms (@<a<<, @A c A) carry their label as the arrow's text.
  CD_ARROWS = %w[@<<< @>>> @VVV @AAA @= @|].freeze
  CD_LABELLED_ARROWS = [
    ["@<", "<<"], ["@>", ">>"], ["@A", "A"], ["@V", "V"],
  ].freeze

  # @<a<< : the label runs to the closing arrow pair; the whole token reads
  # as one symbol carrying the raw text (the CD table keeps it as a cell).
  def labelled_cd_arrow(open, close)
    label = ["rep", 0, 5, "repetition",
             ["seq", ["look", false, ["alt", *close.chars.map { |c| ["str", c] }]], ["re", "."]]]
    [["as", "symbols", ["seq", ["str", open], label, ["str", close]]]]
  end
  ROW_BREAKS = %w[cr newline].freeze
  ROW_BREAK_CAPTURE = "\\\\".freeze
  MOD_LITERALS = %w[pod].freeze
  FRACTION_COMMANDS = %w[dfrac tfrac cfrac].freeze
  BINOM_COMMANDS = %w[dbinom tbinom].freeze
  FONT_COMMANDS = %w[
    scriptscriptstyle scriptstyle textstyle normalsize footnotesize
    scriptsize tiny Huge LARGE Large huge small large
    mathsfit boldsymbol mathnormal mathscr
    textnormal textup textmd textsl textsc textsf texttt
    tt sf sc sl it bm emph
  ].freeze
  # Delimiter sizing: consumed with its operand (\big x keeps x).
  SIZES = %w[Biggl biggl Bigg bigg Bigl bigl Bigm bigm Bigr bigr Big big].freeze
  UNARY_ALIASES = %w[bcancel xcancel vphantom hphantom widehat widetilde].freeze
  # No Plurimath model wraps the argument, so these read through the fonts
  # node (a FontStyle the writers pass through for an unknown name); the
  # argument stays visible. (\atop is infix; see with_atop.)
  WRAP_IN_FONT = %w[
    mathop mathbin mathrel mathpunct mathord mathinner mathllap mathrlap
    mathclap llap rlap clap raisebox reflectbox tag hbox
    widecheck wideparen widehatinner widetildeinner
  ].freeze
  # Consumed as a space: no Plurimath model for them (\nolimits still
  # leaves ^/_ as side scripts). \vcenter groups like \Set, whose braces
  # stay as an ordinary group once the name is consumed; \mathstrut is an
  # invisible strut; \includegraphics (with its arguments) is not math.
  CONSUME = %w[nolimits nobreak nonumber notag allowbreak startExp endExp vcenter Set mathstrut].freeze
  # \kern 1em and friends read as a space.
  KERN_COMMANDS = %w[hspace kern mkern mskip].freeze
  KERN_UNITS = %w[mu em ex px pt mm cm in bp dd cc sp].freeze
  # Stage command names a longer symbol spelling may extend (\sqrtbottom
  # before \sqrt, \errbarcircle before \err); see conflicting_spellings.
  ARGUMENT_COMMANDS = %w[sqrt rule].freeze
  # \overrightarrow{AB}: the command reads as a unary accent over its body
  # (the sinh argument shape); Plurimath builds the arrow symbol itself.
  # \Overrightarrow is KaTeX's long-arrow spelling of the same shape.
  # \overgroup renders the overbrace glyph without its extender.
  OVERSET_ARROWS = %w[
    overrightarrow overleftarrow overleftrightarrow Overrightarrow overgroup
    overleftharpoon overrightharpoon
  ].freeze
  # \undergroup renders the underbrace glyph without its extender; Plurimath
  # reads it as an Underset of the brace glyph.
  UNDERTSET_ARROWS = %w[
    underleftarrow underrightarrow underleftrightarrow undergroup
    underleftharpoon underrightharpoon
  ].freeze
  SYMBOL_SPELLINGS = %w[
    lvert rvert rVert TeX LaTeX updownarrow KaTeX angl phase not Upsilon upUpsilon
    err fracerr superr suberr sqrterr { } hdashline
  ].freeze
  # \blue{a}: the colour shorthand IS the colour; Plurimath's mapper builds
  # Color(colour, body) from the binary capture with only a first value.
  COLOR_SHORTHANDS = %w[blue red green].freeze
  # \htmlId{id}{body} / \htmlStyle{css}{body}: the attribute argument is
  # HTML-only, consumed uncaptured; the body reads through the fonts node.
  ATTRIBUTE_WRAPPERS = %w[htmlId htmlStyle].freeze
  LONG_RELATIONS = %w[
    longrightarrow Longrightarrow longleftarrow Longleftarrow
    longleftrightarrow Longleftrightarrow longmapsto
  ].freeze
  BARE_SYMBOLS = ["`", ")", "]", "~"].freeze
  EXTENSIBLE_ARROWS = %w[
    xrightarrow xleftarrow xleftrightarrow xrightleftarrows xleftrightarrows
    xmapsto xhookrightarrow xhookleftarrow
    xrightleftharpoons xleftrightharpoons xtwoheadrightarrow xtwoheadleftarrow
    xrightequilibrium xleftequilibrium
    xrightharpoonup xrightharpoondown xleftharpoonup xleftharpoondown
    xRightarrow xLeftarrow xLeftrightarrow
  ].freeze

  def stage_command_names
    @stage_command_names ||= (
      FONT_COMMANDS + SIZES + UNARY_ALIASES + WRAP_IN_FONT + CONSUME +
      KERN_COMMANDS + OVERSET_ARROWS + UNDERTSET_ARROWS + SYMBOL_SPELLINGS +
      COLOR_SHORTHANDS + ATTRIBUTE_WRAPPERS + LONG_RELATIONS +
      EXTENSIBLE_ARROWS + ARGUMENT_COMMANDS +
      %w[mathchoice genfrac includegraphics smash operatorname]
    ).select { |n| n.match?(/\A[A-Za-z]+\z/) }.uniq
  end

  # Every data/latex-symbols.json spelling that strictly extends a stage
  # command name stays ahead of the stage commands (\bigcup before \big,
  # \angle before \angl, \notin before \not, \updownarrows before
  # \updownarrow, \smashtimes before \smash, ...).
  def conflicting_spellings
    @conflicting_spellings ||= begin
      data = JSON.parse(File.read(File.join(ROOT, "data/latex-symbols.json")))
      data.fetch("symbols").map { |s| s.fetch("spelling") }
           .select { |spelling| stage_command_names.any? { |p| spelling.length > p.length && spelling.start_with?(p) } }
           .sort_by { |s| [-s.length, s] }
    end
  end

  def with_corpus_vocabulary(rules)
    rules
      .then { |r| with_environments(r) }
      .then { |r| with_row_breaks(r) }
      .then { |r| with_mod_family(r) }
      .then { |r| with_fraction_and_color_commands(r) }
      .then { |r| with_atop(r) }
      .then { |r| with_above(r) }
      .then { |r| with_over_cells(r) }
      .then { |r| with_left_right_boundary(r) }
      .then { |r| with_command_vocabulary(r) }
  end

  # \left and \right are TeX control words followed by a delimiter (never a
  # letter); without the lookahead, the optional "." fallback lets \left
  # swallow \leftarrow, \leftrightarrow, \leftharpoonup and every other
  # \left* spelling letterwise.
  def with_left_right_boundary(rules)
    no_letter = ["look", false, ["re", "[a-zA-Z]"]]
    left_cap = ["as", "left", ["str", "\\left"]]
    right_cap = ["as", "right", ["str", "\\right"]]
    rules.merge(%w[left_right over_class].filter_map do |name|
      next unless rules.key?(name)

      [name, rules.fetch(name).transform_values do |expr|
        expr
          .then { |e| deep_replace(e, left_cap, ["seq", left_cap, no_letter]) }
          .then { |e| deep_replace(e, right_cap, ["seq", right_cap, no_letter]) }
      end]
    end.to_h)
  end

  # {a\above 1.0pt b}: the TeX primitive generalised fraction, a rule
  # thickness between the dividend and the divisor. The bare shape sits in
  # expression beside \over; over_class takes the braced shape (a bare
  # dividend there would left-recurse through iteration).
  def with_above(rules)
    dimension = ["seq",
      ["rep", 0, nil, "repetition", ["alt", ["re", "[0-9]"], ["str", "."]]],
      ["alt", *KERN_UNITS.map { |u| ["str", u] }]]
    bare = ["seq", ["as", "dividend", ["ref", "iteration"]], ["str", "\\above"],
      dimension, ["as", "divisor", ["ref", "iteration"]],
      ["rep", 0, 1, "maybe", ["ref", "expression"]]]
    items = ["as", "items", ["rep", 0, nil, "repetition", ["ref", "expression"]]]
    braced = ["seq", ["str", "{"], ["as", "dividend", items], ["str", "\\above"],
      dimension, ["as", "divisor", items], ["str", "}"]]
    insert = lambda do |exprs, rule, shape|
      exprs.transform_values do |expr|
        alts = expr.first == "alt" ? expr.drop(1) : [expr]
        over = alts.index { |a| Array(a).flatten.include?("\\over") }
        abort "\\over alternative not found in #{rule}" if over.nil?
        ["alt", *alts.insert(over.next, shape)]
      end
    end
    rules.merge("expression" => insert.(rules.fetch("expression"), "expression", bare))
          .merge("over_class" => insert.(rules.fetch("over_class"), "over_class", braced))
  end

  # A bare \over inside a table cell: the cell's expression alone prefers
  # its shorter match and strands the \over before \end, so the over shape
  # (and the stacking variants) is tried ahead of it.
  def with_over_cells(rules)
    shapes =(["\\over"] + STACK_SYMBOLS).map do |sym|
      ["seq", ["as", "dividend", ["ref", "iteration"]], ["str", sym],
       ["as", "divisor", ["ref", "iteration"]],
       ["rep", 0, 1, "maybe", ["ref", "expression"]]]
    end
    target = ["as", "table_data", ["ref", "expression"]]
    replacement = ["as", "table_data", ["alt", *shapes, ["ref", "expression"]]]
    rules.merge("sequence" => rules.fetch("sequence").transform_values { |expr|
      deep_replace(expr, target, replacement)
    })
  end

  def deep_replace(expr, target, replacement)
    return replacement if expr == target
    return expr unless expr.is_a?(Array)

    expr.map { |node| deep_replace(node, target, replacement) }
  end

  # {a \atop b}, {a \brace b} and {a \brack b} stack like {a \over b};
  # Plurimath reads them all as Over (the bar/brace/brack glyph is the
  # consumer's Over).
  def with_atop(rules)
    over_atop = lambda do |exprs, rule|
      exprs.transform_values do |expr|
        alts = expr.first == "alt" ? expr.drop(1) : [expr]
        over = alts.index { |a| Array(a).flatten.include?("\\over") }
        abort "\\over alternative not found in #{rule}" if over.nil?
        variants = STACK_SYMBOLS.map { |sym| deep_substitute(alts[over], "\\over", sym) }
        # A body that was not an alternative list becomes one of two
        # alternatives (itself, and its \atop variant).
        ["alt", *alts.insert(over.next, *variants)]
      end
    end
    rules
      .merge("expression" => over_atop.(rules.fetch("expression"), "expression"))
      .merge("over_class" => over_atop.(rules.fetch("over_class"), "over_class"))
  end

  STACK_SYMBOLS = ["\\atop", "\\brace", "\\brack"].freeze

  # The \over alternative of the rule again, with the stacking symbol in
  # its place.
  def deep_substitute(over_alt, from, to)
    return over_alt if over_alt.is_a?(String)

    case over_alt.first
    when "as" then ["as", over_alt[1], deep_substitute(over_alt[2], from, to)]
    when "seq" then ["seq", *over_alt.drop(1).map { |n| deep_substitute(n, from, to) }]
    when "alt" then ["alt", *over_alt.drop(1).map { |n| deep_substitute(n, from, to) }]
    when "rep" then ["rep", over_alt[1], over_alt[2], over_alt[3], deep_substitute(over_alt[4], from, to)]
    when "str" then over_alt[1] == from ? ["str", to] : over_alt
    else over_alt
    end
  end

  def with_environments(rules)
    rules.merge("environment" => rules.fetch("environment").transform_values do |expr|
      names = expr.drop(1).filter_map { |a| a.dig(2, 1) }
      # PEG ordered choice: a name that prefixes a longer one (align /
      # aligned, gather / gathered) must be tried after it.
      ["alt", *(names + EXTRA_ENVIRONMENTS).uniq.sort_by { |n| [-n.length, n] }.map do |e|
        ["as", "environment", ["str", e]]
      end]
    end)
  end

  # \cr and \newline break the row like \\\\; they share its capture (the
  # configuration renames it to row_break), and they must win before the
  # symbol spellings can read \cr as the letters c, r.
  def with_row_breaks(rules)
    additions = ROW_BREAKS.map do |name|
      ["as", ROW_BREAK_CAPTURE, ["seq", ["ref", "slash"], ["str", name]]]
    end
    rules.merge("symbol_text_or_integer" => rules.fetch("symbol_text_or_integer").transform_values do |expr|
      alts = expr.drop(1)
      idx = alts.index { |a| Array(a).flatten.include?("symbol_class_commands") }
      abort "symbol_class_commands alternative not found in symbol_text_or_integer" if idx.nil?
      ["alt", *alts.insert(idx, *additions)]
    end)
  end

  def with_mod_family(rules)
    additions = MOD_LITERALS.map { |name| ["as", "binary", ["str", name]] }
    rules.merge("underover_classes" => rules.fetch("underover_classes").transform_values do |expr|
      ["alt", *expr.drop(1), *additions]
    end)
  end

  # \dfrac/\tfrac keep their own literal (the mapper maps them to frac);
  # \frac12 reads two single-digit arguments before the argument rules can
  # read 12 as one number. \textcolor and friends share the \color node:
  # first_value is the color, second_value the colored body (\fcolorbox
  # drops its border-color argument, which Plurimath has no model for).
  def with_fraction_and_color_commands(rules)
    binary_arg = ->(capture) { ["as", capture, ["ref", "intermediate_exp"]] }
    two_args = lambda do |name|
      ["as", "binary", ["seq", ["ref", "slash"],
        ["as", "binary", ["str", name]],
        binary_arg.(:first_value), binary_arg.(:second_value)]]
    end
    # the digits read as number nodes (the model keeps the number capture;
    # a bare text capture does not survive the typed model)
    digit = ["as", "number", ["re", "[0-9]"]]
    frac_digits = ["as", "binary", ["seq", ["ref", "slash"],
      ["as", "binary", ["str", "frac"]],
      ["as", "first_value", digit], ["as", "second_value", digit]]]
    body = ["rep", 0, 1, "maybe", ["as", "second_value", ["ref", "intermediate_exp"]]]
    textcolor = ["as", "binary", ["seq", ["ref", "slash"],
      ["as", "binary", ["str", "textcolor"]],
      ["as", "first_value", ["ref", "color"]], body]]
    colorbox = ["as", "binary", ["seq", ["ref", "slash"],
      ["as", "binary", ["str", "colorbox"]],
      ["as", "first_value", ["ref", "color"]],
      ["as", "second_value", ["ref", "intermediate_exp"]]]]
    fcolorbox = ["as", "binary", ["seq", ["ref", "slash"],
      ["as", "binary", ["str", "fcolorbox"]],
      ["as", "first_value", ["ref", "color"]],
      # the border color: the color rule consumes its own braces
      ["ref", "color"],
      ["as", "second_value", ["ref", "intermediate_exp"]]]]
    additions = [frac_digits, *FRACTION_COMMANDS.map { |n| two_args.(n) },
                 *BINOM_COMMANDS.map { |n| two_args.(n) },
                 textcolor, colorbox, fcolorbox]
    rules.merge("binary_functions" => rules.fetch("binary_functions").transform_values do |expr|
      ["alt", *additions, *expr.drop(1)]
    end)
  end

  # Everything on symbol_class_commands, prepended so the stage
  # alternatives win before the symbol spellings can read them letterwise.
  # Spellings that extend a stage name come first, longest ahead of
  # shortest (\bigcup before \big).
  def with_command_vocabulary(rules)
    additions = [
      *conflicting_spellings.map { |s| spelling_alternative(s) },
      *UNARY_ALIASES.map { |n| unary_alternative(n) },
      *(OVERSET_ARROWS + UNDERTSET_ARROWS).map { |n| unary_alternative(n) },
      *COLOR_SHORTHANDS.map { |n| color_shorthand_alternative(n) },
      *ATTRIBUTE_WRAPPERS.map { |n| attribute_wrapper_alternative(n) },
      mathchoice_alternative,
      genfrac_alternative,
      includegraphics_alternative,
      # \rule{width}{height}: a filled box reads as a space, both dimensions
      # consumed.
      ["as", "space", ["seq", ["ref", "slash"], ["str", "rule"], braced_any, braced_any]],
      smash_alternative,
      font_alternative("smash"),
      *WRAP_IN_FONT.map { |n| font_alternative(n) },
      *CONSUME.map { |n| consume_alternative(n) },
      *KERN_COMMANDS.flat_map { |n| kern_alternatives(n) },
      *EXTENSIBLE_ARROWS.flat_map { |n| extensible_arrow_alternative(n) },
      *FONT_COMMANDS.map { |n| font_alternative(n) },
      *SIZES.map { |n| size_alternative(n) },
      *SYMBOL_SPELLINGS.map { |n| symbol_alternative(n) },
      *LONG_RELATIONS.map { |n| symbol_alternative(n) },
      *operatorname_alternatives,
      *BARE_SYMBOLS.map { |c| ["as", "symbols", ["str", c]] },
      *CD_ARROWS.map { |c| ["as", "symbols", ["str", c]] },
      *CD_LABELLED_ARROWS.flat_map { |(open, close)| labelled_cd_arrow(open, close) },
    ]
    rules.merge("symbol_class_commands" => rules.fetch("symbol_class_commands").transform_values do |expr|
      ["alt", *additions, *expr.drop(1)]
    end)
  end

  # \bcancel 5, \bcancel{5}, \vphantom{x}: the unary argument shapes of
  # the legacy vocabulary, with the matched name for the mapper to alias.
  def unary_alternative(name)
    ["as", "unary_functions", ["seq", ["ref", "slash"],
      ["as", "unary", ["str", name]],
      ["as", "first_value", ["alt", ["ref", "left_right"], ["ref", "intermediate_exp"]]]]]
  end

  # \blue{a}: the shorthand's body is the ONLY argument (the colour rides on
  # the command name; Plurimath's mapper builds Color(colour, body)).
  def color_shorthand_alternative(name)
    ["as", "binary", ["seq", ["ref", "slash"],
      ["as", "binary", ["str", name]],
      ["as", "first_value", ["ref", "intermediate_exp"]]]]
  end

  # \htmlId{id}{body}: the attribute argument is consumed uncaptured and the
  # braced body rides the fonts node, like \smash's optional bracket (the
  # body is a full expression: \htmlId{a}{a+} keeps its hanging operator).
  def attribute_wrapper_alternative(name)
    ["seq", ["ref", "slash"], ["as", "fonts", ["str", name]], braced_any,
     ["as", "intermediate_exp", ["seq", ["str", "{"],
       ["as", "expression", ["ref", "expression"]], ["str", "}"]]]]
  end

  # \mathchoice{D}{T}{S}{SS}: the display variant is the one Plurimath can
  # carry; the style, script and scriptscript variants are consumed.
  def mathchoice_alternative
    ["seq", ["ref", "slash"], ["as", "fonts", ["str", "mathchoice"]],
     ["str", "{"], ["as", "intermediate_exp", ["ref", "expression"]], ["str", "}"],
     braced_any, braced_any, braced_any]
  end

  # \genfrac{left}{right}{thickness}{style}{num}{den}: the delimiter,
  # rule-thickness and style arguments are consumed (KaTeX also admits a
  # bare delimiter token); the fraction reads like \frac.
  def genfrac_alternative
    not_brace = [["look", false, ["str", "{"]], ["look", false, ["str", "}"]]]
    delim = ["alt", braced_any,
             ["seq", ["str", "\\"], *not_brace, ["re", "."]],
             ["seq", *not_brace, ["look", false, ["str", "\\"]], ["re", "."]]]
    ["as", "binary", ["seq", ["ref", "slash"], ["as", "binary", ["str", "genfrac"]],
      delim, delim, braced_any, braced_any,
      ["as", "first_value", ["ref", "intermediate_exp"]],
      ["as", "second_value", ["ref", "intermediate_exp"]]]]
  end

  # \includegraphics[...]{path}: an image is not math; both arguments are
  # consumed.
  def includegraphics_alternative
    optional_bracket = ["rep", 0, 1, "maybe", ["seq",
      ["str", "["],
      ["rep", 0, nil, "repetition", ["seq", ["look", false, ["str", "]"]], ["re", "."]]],
      ["str", "]"]]]
    ["as", "space", ["seq", ["ref", "slash"], ["str", "includegraphics"],
      optional_bracket, braced_any]]
  end

  def command_prefix(name)
    ["seq", ["ref", "slash"], ["str", name]]
  end

  # \smash[b]{2}: the optional bracket argument is consumed uncaptured so
  # the fonts node wraps only the braced body.
  def smash_alternative
    optional_bracket = ["rep", 0, 1, "maybe", ["seq",
      ["str", "["],
      ["rep", 0, nil, "repetition", ["seq", ["look", false, ["str", "]"]], ["re", "."]]],
      ["str", "]"]]]
    ["seq", ["ref", "slash"], ["as", "fonts", ["str", "smash"]], optional_bracket,
     ["as", "intermediate_exp", ["seq", ["str", "{"],
       ["as", "intermediate_exp", ["ref", "intermediate_exp"]], ["str", "}"]]]]
  end

  # \nolimits, \nobreak: no Plurimath model for them, so they read as a
  # space (\nolimits still leaves ^/_ as side scripts).
  def consume_alternative(name)
    ["as", "space", ["seq", command_prefix(name)]]
  end

  # \kern 1em, \mkern 1mu, \hspace*{1em}: a spacing command reads as a
  # space; Plurimath builds Text(" ") from the space capture regardless of
  # the matched text.
  def kern_alternatives(name)
    dimension = ["seq",
      ["rep", 0, nil, "repetition", ["alt", ["re", "[0-9]"], ["str", "."]]],
      ["alt", *KERN_UNITS.map { |u| ["str", u] }]]
    star = ["rep", 0, 1, "maybe", ["str", "*"]]
    [
      ["as", "space", ["seq", ["ref", "slash"], ["str", name], star, dimension]],
      ["as", "space", ["seq", ["ref", "slash"], ["str", name], star, braced_any]],
    ]
  end

  # \overrightarrow{AB}: the command reads as the arrow symbol set over
  # (overset) or under (underset) its body, the binary Plurimath already
  # has; the mapper aliases the command name to the class.
  def set_arrow_alternative(name, symbol, _command)
    ["as", "binary", ["seq", ["ref", "slash"],
      ["as", "binary", ["str", name]],
      ["as", "first_value", ["seq", ["ref", "slash"], ["as", "symbols", ["str", symbol]]]],
      ["as", "second_value", ["ref", "intermediate_exp"]]]]
  end

  # \xrightarrow[under]{over}: the arrow symbol's name as the symbols text
  # with the two optional arguments as sibling subscript and supscript
  # captures, which Plurimath renders as the under/over of the arrow. The
  # argument combinations are ordered alternatives (as the legacy script
  # shapes are), not independent optionals: two maybes in one sequence
  # would each normalize to an empty-text wrapper and collide.
  def extensible_arrow_alternative(name)
    # both arguments ride on intermediate_exp (its bracket machinery for
    # [\under], its braces for {\over}, whose content it unwraps)
    bracket = ["as", "subscript", ["ref", "intermediate_exp"]]
    braces = ["as", "supscript", ["ref", "intermediate_exp"]]
    [[bracket, braces], [braces, bracket], [braces], [bracket], []].map do |parts|
      ["seq", ["ref", "slash"], ["as", "symbols", ["str", name]], *parts]
    end
  end

  def font_alternative(name)
    ["seq", ["ref", "slash"], ["as", "fonts", ["str", name]],
     ["as", "intermediate_exp", ["alt", ["ref", "binary_functions"], ["ref", "intermediate_exp"]]]]
  end

  # \bigl\{, \Bigr\}: a sized delimiter is the size command's operand; a
  # bare paren node rides the fonts body beside the usual operands.
  def size_alternative(name)
    operand = ["alt", ["ref", "binary_functions"], ["ref", "intermediate_exp"],
               ["as", "intermediate_exp", ["ref", "lparen"]],
               ["as", "intermediate_exp", ["ref", "rparen"]]]
    ["seq", ["ref", "slash"], ["as", "fonts", ["str", name]],
     ["as", "intermediate_exp", operand]]
  end

  def symbol_alternative(name)
    ["seq", ["ref", "slash"], ["as", "symbols", ["str", name]]]
  end

  # A symbol spelling repeated ahead of the stage commands, so that
  # \bigcup keeps parsing as itself when \big exists.
  def spelling_alternative(name)
    ["seq", ["ref", "slash"], ["as", "symbols", ["str", name]]]
  end

  def braced_any
    ["seq", ["str", "{"],
     ["rep", 0, nil, "repetition", ["seq", ["look", false, ["str", "}"]], ["re", "."]]],
     ["str", "}"]]
  end

  # \operatorname{asin}, \operatorname*{asin} and \operatorname g without
  # braces read the argument as the symbol's text.
  def operatorname_alternatives
    content = ["as", "symbols", ["rep", 0, nil, "repetition", ["re", "[^}]"]]]
    [
      ["seq", ["ref", "slash"], ["str", "operatorname"], ["rep", 0, 1, "maybe", ["str", "*"]],
       ["str", "{"], content, ["str", "}"]],
      ["seq", ["ref", "slash"], ["str", "operatorname"],
       ["as", "symbols", ["re", "[a-zA-Z]"]]],
    ]
  end

  # The legacy root under one capture, so that the declared bindings can
  # carry the whole raw tree (a `raw` binding) without naming its fields.
  def tree_rules
    @markers.map { |m| "  #{tree_rule(m)} = (#{rule_name(@data['root'], m)}) as #{TREE_CAPTURE}" }
  end

  def entries = @markers.map { |m| "entry #{m}: #{tree_rule(m)}" }

  def bindings
    @markers.flat_map do |m|
      ["bindings #{tree_rule(m)} {", "  #{TREE_CAPTURE} -> #{TREE_CAPTURE} (raw)",
       "  #{TREE_CAPTURE} -> #{MODEL} (any)", "}", ""]
    end[0..-2]
  end

  # The lines of one rule (once, or once per marker when specialised)
  # followed by the rules split out of it.
  def define(name, exprs)
    abort "rule #{name} defined twice" if @defined[name]
    @defined[name] = true
    extra = []
    exprs = exprs.transform_values { |e| hoist_nested(name, e, extra, exprs.key?("*"), top: true) }
    expr = exprs["*"]
    if expr && expr.first == "alt" && expr.size - 1 > CHUNK
      branches = expr.drop(1)
      branches = share_runs(name, branches, extra) if dependent?(expr)
      branches = chunk(name, branches, extra) while branches.size > CHUNK
      exprs = { "*" => ["alt", *branches] }
    end
    markers = @specialised[name] ? @markers : [nil]
    markers.map { |m| format_rule(rule_name(name, m), exprs[m] || exprs.fetch("*"), m) } + extra
  end

  def helper(name, kind, expr, extra)
    @counters[[name, kind]] += 1
    helper = "#{name}_#{kind}#{@counters[[name, kind]]}"
    abort "helper rule #{helper} collides with a Plurimath rule" if @rules.key?(helper)
    @specialised[helper] = true if dependent?(expr)
    extra.concat(define(helper, { "*" => expr }))
    ["ref", helper]
  end

  # Maximal runs of MIN_RUN or more marker-independent branches of a
  # specialised rule move into one shared rule <rule>_run<k>.
  def share_runs(name, branches, extra)
    out = []
    run = []
    flush = lambda do
      run.size >= MIN_RUN ? out << helper(name, "run", ["alt", *run], extra) : out.concat(run)
      run = []
    end
    branches.each do |branch|
      if dependent?(branch)
        flush.call
        out << branch
      else
        run << branch
      end
    end
    flush.call
    out
  end

  # Consecutive groups of CHUNK branches become rules <rule>_part<k>.
  def chunk(name, branches, extra)
    branches.each_slice(CHUNK).map do |group|
      group.size == 1 ? group.first : helper(name, "part", ["alt", *group], extra)
    end
  end

  # Inline alternatives longer than HOIST become rules <rule>_alt<k>.
  def hoist_nested(name, expr, extra, shared, top: false)
    case expr.first
    when "alt"
      kids = expr.drop(1).map { |e| hoist_nested(name, e, extra, shared) }
      if !top && kids.size > HOIST
        abort "#{name}: cannot hoist from a per-marker rule body" unless shared
        return helper(name, "alt", ["alt", *kids], extra)
      end
      ["alt", *kids]
    when "seq" then ["seq", *expr.drop(1).map { |e| hoist_nested(name, e, extra, shared) }]
    when "rep" then [*expr[0, 4], hoist_nested(name, expr[4], extra, shared)]
    when "as", "look" then [expr[0], expr[1], hoist_nested(name, expr[2], extra, shared)]
    else expr
    end
  end

  def dependent?(expr) = refs(expr).any? { |r| @specialised[r] }

  # Rules whose graph differs between markers, closed over "references a
  # specialised rule".
  def specialised_rules
    set = @rules.reject { |_, exprs| exprs.key?("*") }.keys
    loop do
      added = @rules.keys.reject { |n| set.include?(n) }.select do |n|
        @rules[n].values.any? { |e| refs(e).any? { |r| set.include?(r) } }
      end
      break if added.empty?

      set.concat(added)
    end
    set
  end

  def refs(expr, acc = [])
    case expr.first
    when "ref" then acc << expr[1]
    when "seq", "alt" then expr.drop(1).each { |e| refs(e, acc) }
    when "rep" then refs(expr[4], acc)
    when "as", "look" then refs(expr[2], acc)
    end
    acc
  end

  def check_names!
    taken = @rules.keys + CLASSES.values.filter_map(&:first) + @markers.map { |m| tree_rule(m) }
    abort "generated rule names collide with Plurimath rules" unless taken.uniq.size == taken.size
    bad = @rules.keys.select { |n| KEYWORDS.include?(n) || n !~ /\A[A-Za-z_][A-Za-z0-9_]*\z/ }
    abort "rule names PARG cannot spell: #{bad.join(', ')}" unless bad.empty?
    used = []
    @rules.each_value { |exprs| exprs.each_value { |e| captures(e, used) } }
    abort "the legacy grammar already captures #{TREE_CAPTURE}" if used.include?(TREE_CAPTURE)
    clash = CAPTURE_RENAMES.values & used
    abort "capture renames collide with legacy captures: #{clash.join(', ')}" unless clash.empty?
  end

  def captures(expr, acc)
    case expr.first
    when "seq", "alt" then expr.drop(1).each { |e| captures(e, acc) }
    when "rep" then captures(expr[4], acc)
    when "look" then captures(expr[2], acc)
    when "as"
      acc << expr[1]
      captures(expr[2], acc)
    end
    acc
  end

  def rule_name(name, marker)
    @specialised[name] && marker ? "#{name}__#{marker}" : name
  end

  def format_rule(lhs, expr, marker)
    if expr.first == "alt"
      branches = expr.drop(1).map { |e| emit(e, marker, :alt) }
      line = "  #{lhs} = #{branches.join(' / ')}"
      return line if line.gsub(/__(?:#{@markers.join('|')})\b/, "").size <= 140 && branches.size <= 6

      "  #{lhs} = {\n      #{branches.join("\n    / ")}\n  }"
    else
      "  #{lhs} = #{emit(expr, marker, :alt)}"
    end
  end

  # ctx: :alt (a choice branch or a rule body), :seq (an element of a
  # sequence) or :primary (operand of a prefix or of `as`).
  def emit(expr, marker, ctx)
    kind = expr.first
    case kind
    when "ref" then rule_name(expr[1], marker)
    when "str" then wrap(lit(expr[1]), ctx, lit_pieces(expr[1]).size > 1 ? :seq : :primary)
    when "re" then char_class(expr[1])
    when "seq"
      wrap(expr.drop(1).map { |e| emit(e, marker, :seq) }.join(" "), ctx, :seq)
    when "alt"
      "(#{expr.drop(1).map { |e| emit(e, marker, :alt) }.join(' / ')})"
    when "rep"
      _, min, max, tag, inner = expr
      body = group(inner, marker)
      if tag == "maybe"
        abort "maybe with min #{min} max #{max}" unless min.zero? && max == 1
        "[#{emit(inner, marker, :alt)}]"
      elsif min.zero? && max.nil? then "*#{body}"
      elsif max.nil? then "#{min}*#{body}"
      else "#{min}*#{max}#{body}"
      end
    when "as"
      name = CAPTURE_RENAMES.fetch(expr[1], expr[1])
      abort "capture name #{expr[1].inspect} cannot be spelled in PARG" unless name.match?(/\A[A-Za-z_][A-Za-z0-9_]*\z/)
      # "" as name: PARG's zero-width marker (str("").as(:name)).
      return "\"\" as #{name}" if expr[2] == ["str", ""]

      "#{group(expr[2], marker)} as #{name}"
    when "look"
      "#{expr[1] ? '&' : '!'}#{group(expr[2], marker)}"
    else abort "unknown IR node #{kind}"
    end
  end

  # The parenthesised operand of a prefix or of `as` (an inline
  # alternative already carries its parentheses).
  def group(expr, marker)
    text = emit(expr, marker, :alt)
    expr.first == "alt" && text.start_with?("(") ? text : "(#{text})"
  end

  # A sequence inside a sequence keeps its parentheses, so the nesting of
  # the atom graph is preserved exactly.
  def wrap(text, ctx, level)
    level == :seq && ctx != :alt ? "(#{text})" : text
  end

  def char_class(pattern)
    helper, rhs = CLASSES.fetch(pattern) { abort "regexp #{pattern.inspect} has no PARG class" }
    return rhs unless helper

    @helpers[helper] = [pattern, rhs]
    helper
  end

  def printable?(char) = char.match?(/\A[\x20-\x7E]\z/)

  # Printable ASCII as "..." (\" and \\ escaped), anything else as %x.
  def lit(str) = lit_pieces(str).join(" ")

  def lit_pieces(str)
    abort "empty literal" if str.empty?
    str.each_char.chunk_while { |a, b| printable?(a) == printable?(b) }.flat_map do |run|
      if printable?(run.first)
        ["\"#{run.join.gsub(/["\\]/) { |c| "\\#{c}" }}\""]
      else
        run.map { |c| format("%%x%02X", c.ord) }
      end
    end
  end

  def header
    o = @data["oracle"]
    marker_docs = @data["markers"].map do |m|
      "#     entry #{m['name']}: decimal #{format('U+%04X', m['decimal'].ord)}, locale #{m['locale'] || '(default)'}, " \
        "matched as #{m['encoded'].inspect} (#{m['atoms']} atoms)"
    end
    spec = @plurimath_specialised.sort.each_slice(6).map { |s| "#     #{s.join(' ')}" }
    <<~TEXT.chomp
      # GENERATED by scripts/generate_grammar.rb from data/latex-atoms.json -- do not edit.
      # Plurimath LaTeX grammar (#{o['repository']} @ #{o['commit']},
      # lib tree #{o['lib_tree']}), Plurimath::Latex::Parse, exported with
      # Ruby #{o['ruby']} / Parsanol #{o['parsanol']}.
      # data/latex-atoms.json sha256:#{Digest::SHA256.hexdigest(@data_bytes)}
      # legacy LaTeX sources:
      #{o['latex_sources'].map { |f, sum| "#   #{f} #{sum}" }.join("\n")}
      #
      # Syntax only: the grammar reproduces the raw tree of
      # Plurimath::Latex::Parse#parse(text), where text is
      # Plurimath::Latex::Parser.new(input).text (see docs/parser-contract.adoc).
      # No model and no transform.
      # Stage extension: \\boxed{...} retains unary "boxed" and its body
      # as unary_functions, the typed equivalent of a box enclosure.
      #
      # Transcription: every Parsanol Entity (rule) is one rule here, under its
      # Plurimath name; every other atom is written inline, mechanically:
      #   str("x")      "x"          (non-printable / non-ASCII chars as %x)
      #   a >> b        a b          a | b      a / b
      #   .as(:n)       (X) as n     .maybe     [X]
      #   .repeat       *(X)         .repeat(1) 1*(X)
      #   .absent?      !(X)         .present?  &(X)
      # Long alternatives are split into rules of their own. A rule reference
      # only adds an Entity wrapper and PEG choice is associative, so no tree
      # changes. In order:
      #   - an inline alternative of more than #{HOIST} branches becomes <rule>_alt<k>;
      #   - in a rule specialised per decimal marker (below), each maximal run
      #     of #{MIN_RUN} or more top-level branches that does not reach the
      #     marker becomes one shared rule <rule>_run<k>, so the
      #     Constants.symbols_constants branches inside symbol_class_commands
      #     are written once, not once per marker;
      #   - a rule-level alternative of more than #{CHUNK} branches becomes a tree
      #     of rules <rule>_part<k> of at most #{CHUNK} branches each, which keeps
      #     the number of order-lint warnings linear.
      #
      # Constructs without a direct PARG form (each one a fixed table in the
      # generator; anything outside the tables stops generation):
      #   match(re)     the class of characters the native engine's regex
      #                 matches, as %x ranges (see the helper rules at the end).
      #                 match(/\\s/) is Unicode White_Space there, wider than
      #                 Ruby's /\\s/; preprocessing leaves only ASCII outside
      #                 \\mbox and \\text groups, where the two agree.
      #   .as("\\\\\\\\")   capture names must be identifiers: written `as row_break`.
      #                 Plurimath::Latex::Parse#parse renames the :"\\\\\\\\" key
      #                 to the String "\\\\\\\\"; Latexmath renames :row_break to
      #                 that String, which gives the same tree.
      #   decimal_marker
      #                 str(Utility.string_to_html_entity(configuration.decimal))
      #                 is fixed per parser instance, so the grammar is
      #                 specialised per marker: every rule that reaches the
      #                 marker is emitted once per marker with a __<entry>
      #                 suffix. Entries:
      #{marker_docs.join("\n")}
      #                 Specialised rules:
      #{spec.join("\n")}
      #                 Known divergence: Plurimath builds the symbol table once
      #                 per process (@@expression). If a process parses with one
      #                 marker and later with another, commands from that table
      #                 keep the first marker inside their arguments. This
      #                 grammar implements the fresh-process behaviour: one
      #                 marker throughout.
      #
      # Bindings: each entry starts at #{TREE_CAPTURE}__<entry>, which captures the
      # legacy root as #{TREE_CAPTURE}, and declares one structural binding,
      # `#{TREE_CAPTURE} -> #{TREE_CAPTURE} (raw)`, that carries the whole raw tree
      # unchanged. The bindings name no model fields; those belong to the
      # typed language model.
    TEXT
  end
end

options = { oracle: nil, export: false, check: false }
OptionParser.new do |o|
  o.banner = "usage: ruby scripts/generate_grammar.rb [--export --oracle DIR] [--check]"
  o.on("--export", "export data/latex-atoms.json again from the pinned Plurimath checkout") { options[:export] = true }
  o.on("--oracle DIR", "pinned Plurimath checkout (with --export)") { |v| options[:oracle] = File.expand_path(v) }
  o.on("--check", "compare instead of writing") { options[:check] = true }
end.parse!(ARGV)
abort "unexpected arguments #{ARGV.inspect}" unless ARGV.empty?
abort "--export needs --oracle DIR" if options[:export] && options[:oracle].nil?
abort "--oracle only applies with --export" if options[:oracle] && !options[:export]

stale = []
if options[:export]
  data = Export.dump(Export.run(options[:oracle]))
  if options[:check]
    stale << DATA unless File.exist?(DATA) && File.binread(DATA) == data
  else
    File.write(DATA, data)
    puts "wrote #{DATA} (#{data.bytesize} bytes)"
  end
else
  data = File.binread(DATA)
end

generator = Generator.new(data)
grammar = generator.generate
norm = generator.normalizer
wrappers = "#{JSON.pretty_generate(
  'format' => 'latexmath-wrappers/1',
  'wrappers' => norm.wrapper_list.merge(Shapes::WRAPPERS).sort.to_h,
  'rules' => norm.counts.sort.to_h,
)}\n"
# The dot entry's rules (every marker normalizes alike), with the capture
# renames the grammar applies, for scripts/generate_model.rb.
normalized = "#{JSON.generate('format' => FORMAT, 'root' => generator.root,
                              'renames' => Generator::CAPTURE_RENAMES, 'rules' => norm.rules)}\n"
outputs = { OUT => grammar, WRAPPERS_OUT => wrappers, NORMALIZED_OUT => normalized }
if options[:check]
  outputs.each { |path, text| stale << path unless File.exist?(path) && File.binread(path) == text.b }
  abort "stale: #{stale.join(', ')}" unless stale.empty?
  puts "up to date"
else
  outputs.each do |path, text|
    File.write(path, text)
    puts "wrote #{path} (#{text.bytesize} bytes)"
  end
end
