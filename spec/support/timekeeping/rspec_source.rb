# frozen_string_literal: true

require "prism"

# Reads RSpec structure from spec source parsed with Prism, for the static
# checks under spec/support/timekeeping that must not load the specs they
# check. Keeping these rules in one place means a fix to how a group, an
# example or a metadata tag is recognised reaches every such check.
module TimekeepingRspecSource
  # RSpec core's group and example methods, aliases included, so an example
  # written with fit or xit is checked like one written with it.
  GROUP_METHODS = %i[describe context example_group fdescribe xdescribe fcontext xcontext].freeze
  EXAMPLE_METHODS = %i[it specify example focus pending skip fit fspecify fexample xit xspecify xexample].freeze
  # Blocks that run while an example runs, not while groups are declared, so
  # a `skip` or `pending` call inside one is a runtime call, not an example.
  RUNTIME_BLOCK_METHODS = %i[
    before after around prepend_before append_before prepend_after append_after let let! subject subject!
  ].freeze

  module_function

  # The parsed program. Raises ArgumentError on a syntax error: Prism still
  # returns a recovered tree, but RSpec cannot load the file, and the
  # recovered tree can drop the very example a check looks for.
  def parse!(source)
    result = Prism.parse(source)
    unless result.success?
      error = result.errors.first
      raise ArgumentError, "the spec source does not parse: line #{error.location.start_line}: #{error.message}"
    end

    result.value
  end

  def group_call?(node)
    GROUP_METHODS.include?(node.name) && (node.receiver.nil? || rspec_receiver?(node.receiver))
  end

  # An example call has a description or a block; a bare `example` with
  # neither is a method call, not an example.
  def example_call?(node)
    EXAMPLE_METHODS.include?(node.name) && node.receiver.nil? && (node.arguments || node.block)
  end

  # { value: true | false } when the call's metadata sets tag, {} when it
  # does not. RSpec reads the first argument as the description, even a
  # hash, and only the arguments after it as metadata. A bare symbol means
  # true; any value other than the literal true counts as unset.
  def tag_setting(node, tag)
    (node.arguments&.arguments || []).drop(1).each_with_object({}) do |argument, setting|
      if argument.is_a?(Prism::SymbolNode)
        setting[:value] = true if argument.unescaped.to_sym == tag
      elsif hash_node?(argument)
        argument.elements.each do |element|
          next unless element.is_a?(Prism::AssocNode) && element.key.is_a?(Prism::SymbolNode) &&
                      element.key.unescaped.to_sym == tag

          setting[:value] = element.value.is_a?(Prism::TrueNode)
        end
      end
    end
  end

  def hash_node?(node)
    node.is_a?(Prism::KeywordHashNode) || node.is_a?(Prism::HashNode)
  end

  def rspec_receiver?(receiver)
    receiver.is_a?(Prism::ConstantReadNode) && receiver.name == :RSpec
  end
  private_class_method :rspec_receiver?
end
