# frozen_string_literal: true

require "json"

module LibTmux
  # Built-in option and hook definitions from the pinned tmux source release.
  module OptionCatalog
    # Metadata for a built-in tmux option.
    class Option
      attr_reader :name, :type, :scopes, :range, :choices

      def initialize(name, definition)
        @name = name
        @type = definition.fetch("type").to_sym
        @scopes = definition.fetch("scopes").map(&:to_sym).freeze
        @range = Range.new(*definition.fetch("range")) if definition.key?("range")
        @choices = definition.fetch("choices", [].freeze)
        @array = definition.fetch("array", false)
        freeze
      end
      private_class_method :new

      # Whether tmux defines the option as an array.
      def array? = @array
    end

    # A built-in hook and the scopes declared by tmux.
    class Hook
      attr_reader :name, :scopes

      def initialize(name, scopes)
        @name = name
        @scopes = scopes.map(&:to_sym).freeze
        freeze
      end
      private_class_method :new
    end

    data =
      JSON.parse(
        File.binread(File.expand_path("../../schema/option-catalog.json", __dir__)),
        freeze: true
      )
    TMUX_VERSION = data.fetch("tmux_version")
    OPTIONS =
      data
        .fetch("options")
        .to_h { |name, definition| [name, Option.__send__(:new, name, definition)] }
        .freeze
    HOOKS =
      data.fetch("hooks").to_h { |name, scopes| [name, Hook.__send__(:new, name, scopes)] }.freeze
    private_constant :TMUX_VERSION, :OPTIONS, :HOOKS

    # The source release for both catalogs, independent of any connected daemon.
    def self.tmux_version = TMUX_VERSION

    # A frozen hash keyed by canonical option name, sorted by name.
    def self.options = OPTIONS

    # A frozen hash keyed by canonical hook name, sorted by name.
    def self.hooks = HOOKS
  end
end
