# frozen_string_literal: true

# Generates the Ractor-safe HTML entity tables of Latexmath::Entities and
# Plurimath::Entities from one source: HTMLEntities' xhtml1 mapping.
#
# Usage:
#   bundle exec ruby scripts/generate_entities.rb --write
#   bundle exec ruby scripts/generate_entities.rb --check \
#     [--plurimath ../plurimath/lib/plurimath/entities.rb]
#
# --write rewrites lib/latexmath/entities.rb and, when --plurimath is given
# (or the sibling workspace checkout exists), plurimath's entities.rb.
# --check compares the generated text with the committed files instead and
# exits 1 when they differ.
require "htmlentities"

module EntitiesGenerator
  XHTML1 = HTMLEntities::MAPPINGS.to_h.fetch("xhtml1")

  PATTERN = <<~'RUBY'
    ENTITY_PATTERN = share(Regexp.new(
      "&(?:([a-z][a-z0-9]{1,7})|#([0-9]{1,7})|#x([0-9a-f]{1,6}))(;|(?=\\n|<))",
      Regexp::IGNORECASE,
    ))
  RUBY

  ENCODE = <<~'RUBY'
    def self.encode(source, *instructions)
      unless instructions == [:hexadecimal]
        raise ArgumentError, "unsupported encoding #{instructions.inspect}"
      end

      encode_hexadecimal(source)
    end

  RUBY

  PATTERNS = <<~'RUBY'
    BASIC_PATTERN = /[<>"'&]/.freeze
    EXTENDED_PATTERN = /[^\u{20}-\u{7E}]/.freeze
    ASCII_ONLY_PATTERN = /\A[\x01-\x7F]*\z/.freeze
  RUBY

  BODY = <<~'RUBY'
    def self.decode(source)
      source.to_s.encode(Encoding::UTF_8).gsub(ENTITY_PATTERN) do |match|
        md = Regexp.last_match
        if md[1] && (codepoint = TABLE[md[1]])
          codepoint.chr(Encoding::UTF_8)
        elsif md[2]
          md[2].to_i(10).chr(Encoding::UTF_8)
        elsif md[3]
          md[3].to_i(16).chr(Encoding::UTF_8)
        else
          match
        end
      end
    end

    def self.encode_hexadecimal(source)
      text = source.to_s.encode(Encoding::UTF_8)
      text = text.gsub(BASIC_PATTERN) { |char| hexadecimal(char) }
      text = text.gsub(EXTENDED_PATTERN) { |char| hexadecimal(char) }
      minimize_encoding(text)
    end

    def self.hexadecimal(char)
      "&#x#{char.codepoints.first.to_s(16)};"
    end
    private_class_method :hexadecimal

    def self.minimize_encoding(string)
      if string.encoding != Encoding::ASCII && string.match?(ASCII_ONLY_PATTERN)
        string.encode(Encoding::ASCII)
      else
        string
      end
    end
    private_class_method :minimize_encoding
  RUBY

  LATEXMATH_COMMENT = <<~COMMENT.chomp
    # Ractor-safe HTML entity decoding and hexadecimal encoding, matching
    # HTMLEntities' xhtml1 flavor (the flavor the preprocessor used).
  COMMENT

  PLURIMATH_COMMENT = <<~COMMENT.chomp
    # Ractor-safe HTML entity decoding and hexadecimal encoding used outside
    # the main Ractor. The xhtml1 table matches HTMLEntities' default flavor;
    # the main Ractor keeps using HTMLEntities itself.
  COMMENT

  def self.indent(text, spaces)
    pad = " " * spaces
    text.lines.map { |line| line.strip.empty? ? line : pad + line }.join
  end

  def self.entities(module_name, comment, encode:)
    parts = []
    parts << "# frozen_string_literal: true"
    parts << ""
    parts << "module #{module_name}"
    parts << indent(comment, 2).chomp
    parts << "  module Entities"
    parts << "    def self.share(value)"
    parts << "      defined?(Ractor) ? Ractor.make_shareable(value) : value"
    parts << "    end"
    parts << "    private_class_method :share"
    parts << ""
    parts << "    TABLE = share({"
    XHTML1.each { |name, codepoint| parts << format('      "%s" => %d,', name, codepoint) }
    parts << "    }.freeze)"
    parts << ""
    parts << indent(PATTERN, 4).chomp
    parts << ""
    parts << indent(PATTERNS, 4).chomp
    parts << ""
    if encode
      parts << indent(ENCODE, 4).chomp
    end
    parts << indent(BODY, 4).chomp
    parts << "  end"
    parts << "end"
    parts.join("\n") + "\n"
  end

  def self.latexmath_text
    entities("Latexmath", LATEXMATH_COMMENT, encode: true)
  end

  def self.plurimath_text
    entities("Plurimath", PLURIMATH_COMMENT, encode: false)
  end

  def self.run(argv)
    root = File.expand_path("..", __dir__)
    check = argv.include?("--check")
    plurimath = argv.include?("--plurimath") ? argv[argv.index("--plurimath") + 1] : nil
    plurimath ||= File.expand_path("../plurimath/lib/plurimath/entities.rb", root)
    plurimath = nil unless File.exist?(plurimath)

    targets = {
      File.join(root, "lib/latexmath/entities.rb") => latexmath_text,
    }
    targets[plurimath] = plurimath_text if plurimath

    failed = false
    targets.each do |path, text|
      if check
        if File.read(path) == text
          puts "#{path} is current"
        else
          puts "#{path} is out of date; run scripts/generate_entities.rb --write"
          failed = true
        end
      else
        File.write(path, text)
        puts "updated #{path}"
      end
    end
    exit 1 if failed
  end
end

EntitiesGenerator.run(ARGV) if $PROGRAM_NAME == __FILE__
