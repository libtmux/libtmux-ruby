# frozen_string_literal: true

require_relative "../test_helper"
require "tmpdir"

# Exercise the type audit with runtime classes and their RBS declarations.
class TypesAuditTest < Minitest::Test
  ROOT = File.expand_path("../..", __dir__)

  def setup
    load File.join(ROOT, "scripts/types") unless defined?(PublicAPI)
  end

  def test_an_inherited_class_method_can_ignore_the_subclass_constructor
    planted(<<~RUBY, <<~RBS) do |api|
      module LibTmux
        class AuditProbeBase
          def self.label = "ready"
          def initialize; end
        end

        class AuditProbeLeaf < AuditProbeBase
          def initialize(scope); end
        end
      end
    RUBY
      module LibTmux
        class AuditProbeBase
          def self.label: () -> String
          def initialize: () -> void
        end

        class AuditProbeLeaf < AuditProbeBase
          def initialize: (untyped) -> void
        end
      end
    RBS
      assert_equal "ready", LibTmux::AuditProbeLeaf.label
      assert_operator api.audit!, :>, 0
    end
  end

  def test_a_public_declaration_the_runtime_lacks_fails
    errors = audit_errors(<<~RUBY, <<~RBS)
      module LibTmux
        class AuditProbeGhost
          def self.build = new
          private_class_method def self.hidden = nil
        end
      end
    RUBY
      module LibTmux
        class AuditProbeGhost
          def self.build: () -> instance
          def self.hidden: () -> nil
          def self.ghost: () -> void
        end
      end
    RBS
    assert_includes errors, "declared public but not callable: LibTmux::AuditProbeGhost.hidden"
    assert_includes errors, "declared public but not callable: LibTmux::AuditProbeGhost.ghost"
  end

  def test_an_export_without_a_declaration_fails
    error =
      assert_raises(PublicAPI::Error) do
        planted("module LibTmux; class AuditProbeBare; end; end", "") { |api| api.audit! }
      end
    assert_equal "missing RBS declaration: LibTmux::AuditProbeBare", error.message
  end

  private

  # The lines `audit!` raises for the planted classes.
  def audit_errors(ruby, rbs)
    planted(ruby, rbs) { |api| assert_raises(PublicAPI::Error) { api.audit! } }.message.lines(
      chomp: true
    )
  end

  # Defines the Ruby source inside LibTmux, declares the RBS beside the
  # shipped signatures, yields a fresh inventory, then removes the classes.
  def planted(ruby, rbs)
    before = LibTmux.constants
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "probe.rbs"), rbs)
      TOPLEVEL_BINDING.eval(ruby, File.join(ROOT, "gems/libtmux/lib/libtmux.rb"))
      yield PublicAPI.new(signatures: [dir])
    end
  ensure
    (LibTmux.constants - before).each { |name| LibTmux.__send__(:remove_const, name) }
  end
end
