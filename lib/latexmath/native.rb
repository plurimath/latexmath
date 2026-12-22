# frozen_string_literal: true

require "json"
require "parsanol"

module Latexmath
  # The MRI native tier: the platform gem's compiled extension defines the
  # transport queries and the two parse requests on this module through
  # magnus (latexmath-rs's `ruby` feature); this Ruby side only reports
  # availability and turns the engine's JSON envelopes into the raw tree,
  # the bound model data and the errors the parser raises on purpose. When
  # the extension is absent (a source install without a Rust toolchain, or
  # an engine without C-extension support), the pure-Ruby Parsanol engine
  # serves instead — see Engine.
  module Native
    SLICE_KEYS = %w[column length line offset value].freeze

    class << self
      # First call performs the lazy extension load: binding the statically
      # linked engine costs on startup, and `require "latexmath"` must stay
      # cheap for consumers that only configure up front.
      def available?
        native_load!
        extension_loaded?
      end

      def extension_loaded?
        native_load! == :loaded
      end

      # The engine's reply for +input+ (normalized caller UTF-8) at +decimal+:
      # the envelope Hash, with the refusal decoded when the engine refused.
      def envelope(input, decimal)
        native_load!
        # Raw trees nest deeper than JSON's default limit of 100.
        JSON.parse(parse_legacy_json(input, decimal), max_nesting: false)
      end

      # The legacy raw tree from the envelope's bound data: Hashes with
      # symbol keys and Parsanol::Slice leaves, the shape the declared
      # Ruby bindings produce on the pure-Ruby engine.
      def raw_tree(value)
        case value
        when Hash
          if value.keys.sort == SLICE_KEYS
            Parsanol::Slice.new(value.fetch("offset"), value.fetch("value").dup.force_encoding(Encoding::UTF_8))
          else
            value.to_h { |key, item| [key.to_sym, raw_tree(item)] }
          end
        when Array then value.map { |item| raw_tree(item) }
        else value
        end
      end

      private

      def native_load!
        state = Thread.current[:latexmath_native_state] ||= :pending
        return state unless state == :pending

        Thread.current[:latexmath_native_state] = load_extension
      end

      # rake-compiler installs the extension under the running Ruby's
      # version directory; a source install puts it on the load path flat.
      def load_extension
        return :loaded if respond_to?(:parse_legacy_json)

        require "latexmath/#{RUBY_VERSION.split(".").take(2).join(".")}/latexmath_native"
        :loaded
      rescue LoadError
        begin
          require "latexmath/latexmath_native"
          :loaded
        rescue LoadError
          :unavailable
        end
      rescue StandardError => e
        unsafe = (defined?(Ractor::IsolationError) &&
                  e.is_a?(Ractor::IsolationError)) ||
                 (defined?(Ractor::UnsafeError) &&
                  e.is_a?(Ractor::UnsafeError))
        raise unless unsafe

        :unavailable
      end
    end

    # The transport functions (abi_version, engine_version,
    # parse_legacy_json, parse_model_json) exist once the extension loads,
    # so the first reference to this module loads it; a platform without
    # the extension stays on the pure-Ruby engine.
    available?
  end
end
