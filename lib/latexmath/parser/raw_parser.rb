# frozen_string_literal: true

module Latexmath
  # The internal raw-tree boundary: the legacy preprocessing, then the
  # grammar, then the declared syntax bindings, which carry the legacy tree.
  #
  # Internal and for tests and parity replay only; not public API. The
  # public Latexmath.parse, which returns the typed LaTeX model, is built on
  # top of it.
  module RawParser
    # +input+: the normalized UTF-8 caller input; +text+: the grammar input
    # (Preprocessor.call); +tree+: the legacy raw tree (Hashes, Arrays and
    # Parsanol::Slice leaves, with the row-break key restored), which is
    # Unwrap of +raw+; +raw+: the grammar's own tree, with the wrappers its
    # shape normalization adds (grammars/latex.wrappers.json); +model+: the
    # same tree as the model binding gives it, the attributes the typed
    # model is built from; +engine+: the engine that produced it.
    Result = Struct.new(:input, :text, :raw, :model, :engine, keyword_init: true) do
      def tree
        @tree ||= RawParser.restore_capture_names(Unwrap.call(raw))
      end
    end

    module_function

    def parse(input, decimal: ".", engine: :auto)
      entry = entry_for(decimal)
      mode = Engine.resolve(engine)
      normalized = normalize_input(input)
      text = Preprocessor.call(normalized)

      if mode == :native
        return native_result(normalized, text, decimal, entry, fallback: engine == :auto)
      end

      ruby_result(normalized, text, decimal, entry)
    end

    # The native tier's result: the latexmath-rs engine runs through the
    # magnus extension and reports the whole boundary in one envelope (the
    # preprocessed text, the legacy raw tree and the bound model data, with
    # the same legacy refusal policy). Input too deep for a worker thread,
    # or over the engine's recursion limit, reruns on the Ruby engine under
    # engine: :auto.
    def native_result(source, ruby_text, decimal, entry, fallback:)
      loaded = Latexmath.artifacts
      if Engine.too_deep_for_native_thread?(ruby_text)
        Engine.record(:native)
        unless fallback
          raise Engine.native_too_deep(
            ruby_text, "nesting depth over #{Configuration::THREAD_NATIVE_DEPTH} off the main thread"
          )
        end

        return ruby_result(source, ruby_text, decimal, entry)
      end

      envelope = Latexmath::Native.envelope(source, decimal)
      if (error = envelope["error"])
        Engine.record(:native)
        case error.fetch("category")
        when "recursion_limit", "call_depth_limit"
          unless fallback
            raise Engine.native_too_deep(source, "the engine's recursion limit")
          end

          return ruby_result(source, ruby_text, decimal, entry)
        when "invalid_argument"
          raise ArgumentError, error.fetch("message")
        else
          raise Engine.native_parse_error(error, source, envelope["text"] || ruby_text)
        end
      end

      Engine.record(:native)
      # The engine's preprocessed text must equal Ruby's (it does byte for
      # byte); Result.text carries Ruby's copy, which keeps the legacy
      # encoding label (US-ASCII when all-ASCII) the oracle records.
      text = envelope.fetch("text")
      raise ArtifactError, "the engines disagree on the preprocessed text" unless text == ruby_text

      bound = envelope.fetch("bound")
      Result.new(input: source, text: ruby_text,
                 raw: Latexmath::Native.raw_tree(bound.fetch(Configuration::TREE_CAPTURE.to_s)),
                 model: bound.fetch(Configuration::MODEL_CAPTURE.to_s), engine: :native)
    end

    # The pure-Ruby engine's result: the grammar shape from the Ruby
    # Parsanol engine, then the declared Ruby bindings.
    def ruby_result(source, text, decimal, entry)
      loaded = Latexmath.artifacts
      shape = Engine.run(loaded.parse, entry, grammar_input(text), source: source)
      bound = loaded.bindings.apply(entry, shape)
      raw, model = [Configuration::TREE_CAPTURE, Configuration::MODEL_CAPTURE].map do |name|
        bound.fetch(name) { raise ArtifactError, "the declared bindings did not produce #{name}" }
      end
      Result.new(input: source, text: text, raw: raw, model: model, engine: Engine.last_engine)
    end

    def entry_for(decimal)
      Configuration::DECIMAL_ENTRIES.fetch(decimal) do
        raise ArgumentError,
              "unsupported decimal marker #{decimal.inspect} " \
              "(supported: #{Configuration::DECIMAL_ENTRIES.keys.map(&:inspect).join(', ')})"
      end
    end

    # The preprocessed text as UTF-8. Preprocessing returns US-ASCII text
    # when nothing outside \text and \mbox groups is non-ASCII (as
    # the legacy preprocessing does); the native engine gives UTF-8 slices
    # either way, and the Ruby engine's slices take the input's encoding.
    def grammar_input(text)
      text.encoding == Encoding::UTF_8 ? text : text.dup.force_encoding(Encoding::UTF_8)
    end

    # +input+ as valid UTF-8, or an ArgumentError.
    def normalize_input(input)
      raise ArgumentError, "input must be a String, got #{input.class}" unless input.is_a?(String)

      text = input.encoding == Encoding::UTF_8 ? input : input.encode(Encoding::UTF_8)
      raise ArgumentError, "input is not valid UTF-8" unless text.valid_encoding?

      text
    rescue EncodingError => e
      raise ArgumentError, "input cannot be converted to UTF-8: #{e.message}"
    end

    # Renames the captures the grammar had to spell differently
    # (Configuration::CAPTURE_RENAMES) back to their legacy keys, keeping
    # key order.
    def restore_capture_names(tree)
      case tree
      when Hash
        tree.to_h do |key, value|
          [Configuration::CAPTURE_RENAMES.fetch(key, key), restore_capture_names(value)]
        end
      when Array then tree.map { |value| restore_capture_names(value) }
      else tree
      end
    end
  end
end
