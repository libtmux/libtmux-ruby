#!/usr/bin/env ruby
# frozen_string_literal: true

require "digest"
require "json"

class TmuxOptionCatalog
  Error = Class.new(StandardError)
  VERSION = "3.8"
  REVISION = "7f2a35ad3321f9ba57a1062ca73b1f3ff26aca53"
  SOURCE_FILES = {
    "options-table.c" => "cbf3b034785b30aeee3d67032f99e9d9b173a321e11b19be1a11c9e9914fc866",
    "tmux.h" => "88f17595490be65d26c060ba4e39548d6fdd552847ef95889c9b7fa8767c1e7a"
  }.freeze
  C_LIMITS = {"SHRT_MAX" => 32_767, "USHRT_MAX" => 65_535,
              "INT_MAX" => 2_147_483_647, "UINT_MAX" => 4_294_967_295}.freeze
  SCOPES = %w[server session window pane].freeze
  TYPES = %w[string number key colour flag choice command].freeze
  TOKEN = %r{/\*.*?\*/|//[^\n]*|"(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'|[A-Za-z_]\w*|-?\d+|\S}m

  def self.read(directory)
    files = SOURCE_FILES.map do |name, sha256|
      contents = File.binread(File.join(directory, name))
      unless Digest::SHA256.hexdigest(contents) == sha256
        raise Error, "#{name} does not match tmux #{VERSION} at #{REVISION}"
      end

      contents
    end
    new(*files).parse
  end

  def initialize(source, header)
    # Keep quoted strings intact so C comments and delimiters inside them are literal.
    @source = source.gsub(/\\\r?\n/, "").gsub(TOKEN) do |token|
      token.start_with?("/*", "//") ? " #{"\n" * token.count("\n")}" : token
    end
    @tokens = @source.scan(TOKEN)
    @bounds = header.scan(/^#define[ \t]+(\w+)[ \t]+(-?\d+)[ \t]*$/).to_h
      .transform_values { |value| Integer(value, 10) }.merge(C_LIMITS)
  end

  def parse
    entries = initializer("const struct options_table_entry options_table")
    raise Error, "missing options table sentinel" unless entries.pop == ["{", ".", "name", "=", "NULL", "}"]

    options, hooks = {}, {}
    macros = hook_macros
    entries.each do |entry|
      if entry.first == "{"
        fields = designators(entry)
        name = literal(fields.fetch("name").join)
        catalog = options
        definition = option(fields)
      else
        macro, open, name_token = entry
        raise Error, "expected a hook invocation" unless open == "(" && entry.last == ")"

        prefix, definition = macros.fetch(macro)
        name = prefix + literal(name_token)
        catalog = hooks
      end
      raise Error, "duplicate entry #{name}" if options.key?(name) || hooks.key?(name)

      catalog[name] = definition
    end
    {"tmux_version" => VERSION, "source_revision" => REVISION, "source_sha256" => SOURCE_FILES,
     "options" => options.sort.to_h, "hooks" => hooks.sort.to_h}
  rescue KeyError => error
    raise Error, "unrecognized options table entry or field #{error.key.inspect}"
  end

  private

  def option(fields)
    type = table_name(fields.fetch("type").join, TYPES)
    result = {"type" => type, "scopes" => scopes(fields)}
    result["array"] = true if fields.fetch("flags", []).include?("OPTIONS_TABLE_IS_ARRAY")
    case type
    when "number"
      result["range"] = %w[minimum maximum].map do |field|
        value = fields.fetch(field, ["0"]).join
        @bounds.fetch(value) { Integer(value, 10) }
      rescue ArgumentError
        raise Error, "unknown numeric bound #{value.inspect}"
      end
    when "choice"
      name = fields.fetch("choices").join
      items = initializer("static const char * #{name}")
      raise Error, "missing sentinel in #{name}" unless items.pop == ["NULL"]

      result["choices"] = items.map { |item| literal(item.join) }
    end
    result
  end

  def hook_macros
    definitions = @source.scan(/^#define[ \t]+(OPTIONS_TABLE_\w*HOOK)\([^)]*\)[ \t]+([^\n]+)$/).to_h
    after = definitions.delete("OPTIONS_TABLE_AFTER_HOOK")
    macros = definitions.transform_values { |definition| ["", scopes(designators(definition.scan(TOKEN)))] }
    if after
      macro, open, prefix = after.scan(TOKEN)
      raise Error, "expected OPTIONS_TABLE_AFTER_HOOK to delegate to a hook macro" unless open == "("

      macros["OPTIONS_TABLE_AFTER_HOOK"] = [literal(prefix), macros.fetch(macro).last]
    end
    macros
  end

  def scopes(fields)
    fields.fetch("scope").join.split("|").map { |word| table_name(word, SCOPES) }
  end

  def table_name(word, names)
    name = word.delete_prefix("OPTIONS_TABLE_").downcase
    return name if word.start_with?("OPTIONS_TABLE_") && names.include?(name)

    raise Error, "unknown table constant #{word.inspect}"
  end

  def literal(token)
    match = /\A"([^"\\]*)"\z/.match(token)
    raise Error, "expected a plain C string in the option table" unless match

    match[1]
  end

  def designators(tokens)
    unless tokens.first == "{" && tokens.last == "}"
      raise Error, "expected a struct initializer in the option table"
    end

    entries(tokens[1...-1]).to_h do |dot, name, equals, *value|
      raise Error, "expected a designated field in the option table" unless dot == "." && equals == "="

      [name, value]
    end
  end

  def initializer(declaration)
    beginning = "#{declaration} [ ] = {".split
    start = @tokens.each_cons(beginning.length).with_index.find { |part, _| part == beginning }&.last
    raise Error, "missing #{declaration}" unless start

    start += beginning.length
    depth = 1
    body = @tokens.drop(start).take_while do |token|
      depth += 1 if token == "{"
      depth -= 1 if token == "}"
      depth.positive?
    end
    raise Error, "unterminated #{declaration}" unless @tokens[start + body.length, 2] == ["}", ";"]

    entries(body)
  end

  def entries(tokens)
    rows = []
    first = 0
    depth = 0
    tokens.each_with_index do |token, index|
      case token
      when "{", "(", "[" then depth += 1
      when "}", ")", "]" then depth -= 1
      when ","
        if depth.zero?
          rows << tokens[first...index]
          first = index + 1
        end
      end
      raise Error, "unbalanced option table initializer" if depth.negative?
    end
    raise Error, "unbalanced option table initializer" unless depth.zero?

    rows << tokens[first..] if first < tokens.length
    rows
  end
end

if $PROGRAM_NAME == __FILE__
  check = ARGV.delete("--check")
  abort "usage: #{__FILE__} [--check] TMUX_SOURCE_DIRECTORY" unless ARGV.length == 1

  begin
    catalog = TmuxOptionCatalog.read(ARGV.first)
    output = JSON.pretty_generate(catalog) + "\n"
    path = File.expand_path("../../gems/libtmux/schema/option-catalog.json", __dir__)
    if check
      abort "option catalog is stale; regenerate it from the pinned tmux source" unless File.file?(path) && File.binread(path) == output
    else
      File.binwrite(path, output)
    end
    puts "tmux #{catalog.fetch("tmux_version")} catalog: #{catalog.fetch("options").length} options and #{catalog.fetch("hooks").length} hooks"
  rescue SystemCallError, TmuxOptionCatalog::Error => error
    abort error.message
  end
end
