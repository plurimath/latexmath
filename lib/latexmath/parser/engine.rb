# frozen_string_literal: true

module Latexmath
  # Runs the grammar on the pure-Ruby Parsanol engine with the legacy
  # grammar's settings (Parsanol's default, strict memo policy), maps
  # failures to Latexmath errors and records the engine that produced the
  # result per thread. The native tier runs the latexmath-rs engine through
  # its magnus extension (Latexmath::Native); RawParser drives both and
  # reruns the Ruby engine when the native tier hits its recursion limit.
  #
  # Internal.
  module Engine
    LAST_ENGINE_KEY = :latexmath_last_engine
    OPENING = ["(", "[", "{"].freeze
    CLOSING = [")", "]", "}"].freeze

    module_function

    def last_engine
      Thread.current[LAST_ENGINE_KEY]
    end

    def native_available?
      Latexmath::Native.available?
    rescue LoadError, StandardError
      false
    end

    # The engine (:native or :ruby) that a parse under +engine+ runs.
    def resolve(engine)
      case engine
      when :auto then native_available? ? :native : :ruby
      when :ruby then :ruby
      when :native
        return :native if native_available?

        raise EngineUnavailable,
              "engine: :native requested but the Latexmath native extension " \
              "is not available on this platform (#{RUBY_PLATFORM}, Ruby #{RUBY_VERSION})"
      else
        raise ArgumentError,
              "unknown engine #{engine.inspect} (use #{Configuration::ENGINES.map(&:inspect).join(', ')})"
      end
    end

    # Parses the preprocessed grammar input +text+ (from +source+) on the
    # Ruby engine and returns the grammar shape. A ParseError reports its
    # position in +source+ (and in +text+).
    def run(artifact, entry, text, source:)
      record(:ruby)
      shape = run_ruby(artifact, entry, text)
      shape
    rescue ParseError => e
      raise in_source(e, source)
    end

    # +error+ (positioned in the grammar input) as a ParseError of the same
    # class positioned in +source+.
    def in_source(error, source)
      text = error.input
      char = error.char_offset && SourceMap.caller_char(source, text, error.char_offset)
      byte = char && source[0, char].bytesize
      message = error.message
      if error.byte_offset
        where = char ? "at character #{char} (byte #{byte})" : "at an unmapped position"
        message = message.sub("LaTeX input rejected at", "LaTeX input rejected #{where}; preprocessed text")
      end
      error.class.new(message, input: source, byte_offset: byte, char_offset: char,
                               grammar_input: text, grammar_byte_offset: error.byte_offset,
                               grammar_char_offset: error.char_offset)
    end

    # The native engine's refusal envelope as the ParseError the producer
    # reports: +byte_offset+ in the caller's +source+, the grammar offsets
    # in the preprocessed +grammar_text+.
    def native_parse_error(error, source, grammar_text)
      # JSON.parse labels pure-ASCII payload strings US-ASCII; the Ruby
      # engine's grammar text is UTF-8-labelled, and the parity spec pins it.
      grammar_text = grammar_text.dup.force_encoding(Encoding::UTF_8) if grammar_text
      byte = error["byte_offset"]
      char = byte && source.byteslice(0, byte).force_encoding(Encoding::UTF_8).scrub.length
      grammar_byte = error["grammar_byte_offset"]
      grammar_char = grammar_byte &&
                     grammar_text.byteslice(0, grammar_byte).force_encoding(Encoding::UTF_8).scrub.length
      where = byte ? " at character #{char} (byte #{byte})" : ""
      detail = error["message"].lines.first.to_s.strip[0, 200]
      ParseError.new("LaTeX input rejected#{where}: #{detail}",
                     input: source, byte_offset: byte, char_offset: char,
                     grammar_input: grammar_text, grammar_byte_offset: grammar_byte,
                     grammar_char_offset: grammar_char)
    end

    def too_deep_for_native_thread?(text)
      return false if Thread.current.equal?(Thread.main)

      depth = 0
      max = 0
      text.each_char do |char|
        if OPENING.include?(char)
          depth += 1
          max = depth if depth > max
        elsif CLOSING.include?(char)
          depth -= 1 if depth.positive?
        end
      end
      max > Configuration::THREAD_NATIVE_DEPTH
    end

    def native_too_deep(text, detail)
      NestingTooDeep.new(
        "LaTeX input nests deeper than the native engine's recursion limit " \
        "(#{detail}); use engine: :ruby or engine: :auto",
        input: text, byte_offset: nil, char_offset: nil,
      )
    end

    def run_ruby(artifact, entry, text)
      reporter = Parsanol::ErrorReporter::Deepest.new
      artifact.root_atom(entry).parse(text, reporter: reporter)
    rescue Parsanol::ParseFailed => e
      raise parse_error(e, reporter, text)
    rescue SystemStackError
      raise NestingTooDeep.new(
        "LaTeX input nests too deeply for the Ruby engine (Ruby stack exhausted)",
        input: text, byte_offset: nil, char_offset: nil,
      )
    rescue Parsanol::PARG::Error, Parsanol::GrammarError => e
      raise ArtifactError, "the grammar artifact cannot be used: #{e.class}: #{e.message}"
    end

    # The legacy grammar runs on the Ruby engine, whose raised cause is the
    # root failure; its Deepest reporter holds the furthest leaf, which is
    # the position the native engine reports directly.
    def parse_error(error, reporter, text)
      cause = reporter&.deepest_cause || error.parse_failure_cause
      byte = cause&.position
      char = byte && text.byteslice(0, byte).force_encoding(Encoding::UTF_8).scrub.length
      where = byte ? " at character #{char} (byte #{byte})" : ""
      ParseError.new("LaTeX input rejected#{where}: #{error.message.lines.first.to_s.strip[0, 200]}",
                     input: text, byte_offset: byte, char_offset: char)
    end

    def record(mode)
      Thread.current[LAST_ENGINE_KEY] = mode
    end

    private_class_method :in_source, :run_ruby, :parse_error
  end
end
