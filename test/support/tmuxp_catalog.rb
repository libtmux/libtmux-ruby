# frozen_string_literal: true

require "json"
require "libtmux/workspace"

module LibTmuxTest
  # tmuxp's example catalog, the structure each accepted file has to produce,
  # and the record of which tmuxp syntax the loader takes.
  #
  # Expected structures come from tmuxp's documented examples and its
  # directory resolution. The integration tests check them on a private tmux.
  module TmuxpCatalog
    DIRECTORY = File.expand_path("../fixtures/tmuxp", __dir__)
    EXPECTED = File.join(DIRECTORY, "expected")
    SYNTAX = File.join(DIRECTORY, "syntax-support.json")
    WORKSPACE_DIR = "${WORKSPACE_DIR}"
    HOME = "${HOME}"
    HOME_DIRECTORY = "/tmuxp-test-home"

    # tmuxp's examples this loader reads.
    LOADED = %w[
      2-pane-vertical.yaml
      3-pane.yaml
      4-pane.yaml
      focus-window-and-panes.yaml
      main-pane-height.yaml
      session-environment.yaml
      shorthands.yaml
      start-directory.yaml
      window-index.yaml
    ].freeze

    # tmuxp's examples this loader refuses, with the message each one raises. A
    # change in the loader fails the case until the entry is updated or removed.
    REFUSED = {
      "2-pane-synchronized.yaml" =>
        "invalid workspace configuration at $.windows[0]; expected supported data-only fields; move callbacks or hooks into explicit application code",
      "blank-panes.yaml" =>
        "invalid workspace configuration at $.windows[0].panes[0]; expected configuration object",
      "env-variables.yaml" =>
        "invalid workspace configuration at $.before_script; expected supported data-only fields; move callbacks or hooks into explicit application code",
      "main-pane-height-percentage.yaml" =>
        "invalid workspace configuration at $.windows[0].options.main-pane-height; expected integer index from zero through 2147483647",
      "minimal.yaml" =>
        "invalid workspace configuration at $.windows[0].window_name; expected window name",
      "options.yaml" =>
        "invalid workspace configuration at $; expected supported data-only fields; move callbacks or hooks into explicit application code",
      "pane-shell.yaml" =>
        "invalid workspace configuration at $.windows[0]; expected supported data-only fields; move callbacks or hooks into explicit application code",
      "plugin-system.yaml" =>
        "invalid workspace configuration at $.plugins; expected supported data-only fields; move callbacks or hooks into explicit application code",
      "skip-send-pane-level.yaml" =>
        "invalid workspace configuration at $.windows[0].window_name; expected window name",
      "skip-send.yaml" =>
        "invalid workspace configuration at $.windows[0].window_name; expected window name",
      "sleep-pane-level.yaml" =>
        "invalid workspace configuration at $.windows[0].window_name; expected window name",
      "sleep-virtualenv.yaml" =>
        "invalid workspace configuration at $.shell_command_before; expected UTF-8 text",
      "sleep.yaml" =>
        "invalid workspace configuration at $.windows[0].window_name; expected window name",
      "suppress-history.yaml" =>
        "invalid workspace configuration at $; expected supported data-only fields; move callbacks or hooks into explicit application code"
    }.freeze

    module_function

    def children
      Dir.children(DIRECTORY).grep(/\.yaml\z/).sort
    end

    def path(name)
      File.join(DIRECTORY, name)
    end

    def workspace(name, home: HOME_DIRECTORY)
      LibTmux::Workspace.load(path(name), environment: { "HOME" => home })
    end

    def expected(name)
      JSON.parse(File.read(File.join(EXPECTED, name.sub(/\.yaml\z/, ".json"))))
    end

    def syntax
      JSON.parse(File.read(SYNTAX))
    end

    # Substitute the test home and source directory used to load the examples.
    def structure(workspace, name)
      base = File.dirname(path(name))
      model = workspace.to_h
      directory =
        lambda do |value|
          if value == HOME_DIRECTORY
            HOME
          elsif value == base
            WORKSPACE_DIR
          elsif value.start_with?("#{base}/")
            "#{WORKSPACE_DIR}#{value.delete_prefix(base)}"
          else
            value
          end
        end
      {
        "source" => nil,
        "session" => {
          "name" => model.fetch("session_name"),
          "start_directory" => directory.call(model.fetch("start_directory")),
          "environment" => model.fetch("environment"),
          "options" => model.fetch("options")
        },
        "windows" =>
          model
            .fetch("windows")
            .map do |window|
              {
                "name" => window.fetch("window_name"),
                "index" => window.fetch("window_index"),
                "layout" => window["layout"],
                "focus" => window.fetch("focus"),
                "start_directory" => directory.call(window.fetch("start_directory")),
                "options" => window.fetch("options"),
                "panes" =>
                  window
                    .fetch("panes")
                    .map do |pane|
                      {
                        "focus" => pane.fetch("focus"),
                        "start_directory" => directory.call(pane.fetch("start_directory")),
                        "environment" => pane.fetch("environment"),
                        "commands" =>
                          pane.fetch("shell_command_before") + pane.fetch("shell_command")
                      }
                    end
              }
            end
      }
    end

    # An undeclared directory defaults to the file's directory in this port.
    def port_expected(name)
      tree = expected(name).merge("source" => nil)
      each_directory(tree) do |holder|
        holder["start_directory"] = WORKSPACE_DIR if holder["start_directory"].nil?
      end
      tree
    end

    # Yields the session, each window and each pane, which carry start_directory.
    def each_directory(tree, &block)
      block.call(tree["session"]) if tree["session"]
      tree
        .fetch("windows")
        .each do |window|
          block.call(window)
          window.fetch("panes").each(&block)
        end
    end
  end
end
