# frozen_string_literal: true

require_relative "../../../test/test_helper"
require_relative "../generate"
require "tmpdir"

class GenerateOptionCatalogTest < Minitest::Test
  TABLE = <<~'C'
    static const char *positions[] = { "top", "bottom", NULL };
    #define OPTIONS_TABLE_HOOK(name) { .name = name, .scope = OPTIONS_TABLE_SESSION }
    #define OPTIONS_TABLE_PANE_HOOK(name) \
      { .name = name, .scope = OPTIONS_TABLE_WINDOW | OPTIONS_TABLE_PANE }
    #define OPTIONS_TABLE_WINDOW_HOOK(name) { .name = name, .scope = OPTIONS_TABLE_WINDOW }
    #define OPTIONS_TABLE_AFTER_HOOK(name) OPTIONS_TABLE_HOOK("after-" name)
    const struct options_table_entry options_table[] = {
      /* { .name = "removed-option", .type = OPTIONS_TABLE_STRING }, */
      { .name = "history-limit", .type = OPTIONS_TABLE_NUMBER, .scope = OPTIONS_TABLE_SESSION,
        .minimum = EXAMPLE_MIN, .maximum = INT_MAX,
        .text = "The string can contain }, commas, /* text */ and \"escaped quotes\"." },
      { .name = "status-position", .type = OPTIONS_TABLE_CHOICE, .scope = OPTIONS_TABLE_SESSION,
        .choices = positions },
      { .name = "command-alias", .type = OPTIONS_TABLE_STRING, .scope = OPTIONS_TABLE_SERVER,
        .flags = OPTIONS_TABLE_IS_ARRAY },
      OPTIONS_TABLE_HOOK("client-created"),
      OPTIONS_TABLE_WINDOW_HOOK("window-created"),
      OPTIONS_TABLE_PANE_HOOK("pane-created"),
      OPTIONS_TABLE_AFTER_HOOK("new-window"),
      { .name = NULL }
    };
  C

  def test_reads_the_option_initializers_and_all_hook_forms
    catalog = TmuxOptionCatalog.new(TABLE, "#define EXAMPLE_MIN -2\n").parse

    assert_equal({
      "command-alias" => {"type" => "string", "scopes" => ["server"], "array" => true},
      "history-limit" => {"type" => "number", "scopes" => ["session"], "range" => [-2, 2_147_483_647]},
      "status-position" => {"type" => "choice", "scopes" => ["session"], "choices" => %w[top bottom]}
    }, catalog.fetch("options"))
    assert_equal({
      "after-new-window" => ["session"], "client-created" => ["session"],
      "pane-created" => %w[window pane], "window-created" => ["window"]
    }, catalog.fetch("hooks"))
  end

  def test_refuses_unknown_option_types
    source = TABLE.sub("OPTIONS_TABLE_CHOICE", "OPTIONS_TABLE_OTHER")
    error = assert_raises(TmuxOptionCatalog::Error) do
      TmuxOptionCatalog.new(source, "#define EXAMPLE_MIN -2\n").parse
    end
    assert_includes error.message, "OPTIONS_TABLE_OTHER"
  end

  def test_refuses_source_bytes_outside_the_pin
    Dir.mktmpdir("libtmux-ruby-option-catalog-") do |directory|
      File.write(File.join(directory, "options-table.c"), TABLE)
      error = assert_raises(TmuxOptionCatalog::Error) { TmuxOptionCatalog.read(directory) }
      assert_includes error.message, "options-table.c does not match tmux 3.8"
    end
  end
end
