# frozen_string_literal: true

module Latexmath
  # The per-Ractor operating state that is not global read-only content:
  # the artifact store, the symbol table, the unwrap wrappers, the native
  # extension state and the engine that produced the last result.
  #
  # Contexts are never shared between Ractors.
  class Context
    SCOPE_KEY = :latexmath_context_scope
    DEFAULT_KEY = :latexmath_default_context
    DEFAULT_LOCK = Mutex.new

    class << self
      # The Context in effect: the innermost Context.with binding, else the
      # Ractor's default Context.
      def current
        Thread.current[SCOPE_KEY] || default
      end

      def with(context)
        previous = Thread.current[SCOPE_KEY]
        Thread.current[SCOPE_KEY] = context
        yield context
      ensure
        Thread.current[SCOPE_KEY] = previous
      end

      def default
        if !defined?(Ractor) || Ractor.current == Ractor.main
          DEFAULT_LOCK.synchronize { @default ||= new }
        else
          Ractor.current[DEFAULT_KEY] ||= new
        end
      end
    end

    attr_accessor :last_engine, :native_state

    def initialize
      @lock = Mutex.new
      @store = {}
      @last_engine = nil
      @native_state = nil
    end

    # The per-Ractor value for +key+, computed once on first use.
    def fetch(key)
      @lock.synchronize do
        return @store[key] if @store.key?(key)

        @store[key] = yield
      end
    end
  end
end
