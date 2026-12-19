# frozen_string_literal: true

module LibTmux
  module Internal
    # Centralizes deferred-interrupt regions for owned resources and cleanup.
    module InterruptGuard
      module_function

      def defer(&block)
        Thread.handle_interrupt(Exception => :never, &block)
      end

      def allow(&block)
        Thread.handle_interrupt(Exception => :immediate, &block)
      end

      def on_blocking(&block)
        Thread.handle_interrupt(Exception => :on_blocking, &block)
      end
    end
  end
end
