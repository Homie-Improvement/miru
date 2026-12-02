# frozen_string_literal: true

require_relative "rspec_source"

# Reads the source of the entry-side section 12.1 regression specs and reports
# examples that switch the Timekeeping owner without the :switches_owner tag.
# `bin/timekeeping-demo regression` runs every untagged example once in each
# ownership state, so an example that switches owners itself would leave the
# state it was run to prove; the tag moves it to the one separate pass.
#
# An example switches the owner when its own body writes one of the columns
# Timekeeping::EntryOwner.for reads (owner, monolith_store) or applies an
# ownership state. Shared hooks, let blocks and helper methods are setup, not
# the example's own subject, and generation or handoff_step writes leave the
# entry owner as it was, so none of them counts. The scan reads source only:
# a switch made inside a method or service the example calls is not seen,
# so such an example needs the tag added by hand.
module TimekeepingOwnerSwitchExamples
  Violation = Data.define(:path, :line, :detail)

  # The spec files the entry-side adaptation to every ownership state covers.
  # TimekeepingDemo::Regression::SPECS also holds invoice and report specs, so
  # it is not reused here.
  SPECS = %w[
    spec/models/timesheet_entry_spec.rb
    spec/policies/timesheet_entry_policy_spec.rb
    spec/requests/api/v1/timesheet_entries/bulk_actions/update_spec.rb
    spec/requests/api/v1/timesheet_entries/bulk_actions/destroy_spec.rb
    spec/requests/api/v1/timesheet_entry/index_spec.rb
    spec/requests/api/v1/cli/timesheet_entries/create_spec.rb
    spec/requests/api/v1/cli/timesheet_entries/update_spec.rb
    spec/requests/api/v1/cli/timesheet_entries/destroy_spec.rb
    spec/mcp/tools/write_tools_spec.rb
    spec/mcp/idempotency_store_spec.rb
    spec/requests/api/v1/agent/timesheet_entries/create_spec.rb
    spec/services/imports/harvest_time_entries_importer_spec.rb
    spec/characterization/timesheet_entry_rules_spec.rb
  ].freeze

  TAG = :switches_owner
  OWNER_COLUMNS = %w[owner monolith_store].freeze
  # Calls that write the columns named in their arguments. Matchers such as
  # include or have_attributes only read them, so they are not listed.
  COLUMN_WRITE_METHODS = %i[update update! update_columns update_all assign_attributes create create!].freeze
  SINGLE_COLUMN_WRITE_METHODS = %i[update_column update_attribute].freeze
  OWNER_SETTERS = %i[owner= monolith_store=].freeze
  OWNER_STATE_CONSTANT = "TimekeepingOwnerState"
  APPLY_STATE_METHOD = :apply!
  # A write on the ownership row whose columns are not literal (a variable,
  # or a hash with a ** splat) may set owner, so it counts as a switch.
  OWNERSHIP_MODEL = "TimekeepingOwnership"

  module_function

  # Every owner switch in one spec file's source that runs in an example not
  # tagged :switches_owner, in source order, reported at the switching call.
  # Raises ArgumentError when the source does not parse.
  def untagged_switches(path, source)
    program = TimekeepingRspecSource.parse!(source)
    switches_in(program, false, false).sort_by { |node| node.location.start_line }.map do |node|
      Violation.new(path:, line: node.location.start_line, detail: node.slice.lines.first.strip)
    end.freeze
  end

  # tagged is whether the nearest :switches_owner setting above node is true.
  # in_example is whether node sits inside an untagged example's own body.
  def switches_in(node, tagged, in_example)
    return [] if !in_example && node.is_a?(Prism::DefNode)

    if node.is_a?(Prism::CallNode) && in_example
      own = owner_switch?(node) ? [node] : []
      return own + children_switches(node, tagged, in_example)
    end

    if node.is_a?(Prism::CallNode)
      return [] if TimekeepingRspecSource::RUNTIME_BLOCK_METHODS.include?(node.name)

      example = TimekeepingRspecSource.example_call?(node)
      if example || TimekeepingRspecSource.group_call?(node)
        tagged = TimekeepingRspecSource.tag_setting(node, TAG).fetch(:value, tagged)
      end
      return [] if example && tagged

      in_example = example
    end
    children_switches(node, tagged, in_example)
  end

  def children_switches(node, tagged, in_example)
    node.compact_child_nodes.flat_map { |child| switches_in(child, tagged, in_example) }
  end

  def owner_switch?(node)
    case node.name
    when APPLY_STATE_METHOD
      node.receiver&.slice&.delete_prefix("::") == OWNER_STATE_CONSTANT
    when *OWNER_SETTERS
      !node.receiver.nil?
    when *SINGLE_COLUMN_WRITE_METHODS
      column = arguments(node).first
      owner_column?(column) || (ownership_receiver?(node) && !literal_column?(column))
    when *COLUMN_WRITE_METHODS
      arguments(node).any? do |argument|
        literal_owner_hash?(argument) || (ownership_receiver?(node) && !literal_hash?(argument))
      end
    else
      false
    end
  end

  def literal_owner_hash?(argument)
    TimekeepingRspecSource.hash_node?(argument) &&
      argument.elements.any? { |element| element.is_a?(Prism::AssocNode) && owner_column?(element.key) }
  end

  def literal_hash?(argument)
    TimekeepingRspecSource.hash_node?(argument) &&
      argument.elements.all? { |element| element.is_a?(Prism::AssocNode) && literal_column?(element.key) }
  end

  def ownership_receiver?(node)
    node.receiver&.slice&.include?(OWNERSHIP_MODEL) || false
  end

  def owner_column?(node)
    literal_column?(node) && OWNER_COLUMNS.include?(node.unescaped)
  end

  def literal_column?(node)
    node.is_a?(Prism::SymbolNode) || node.is_a?(Prism::StringNode)
  end

  def arguments(node)
    node.arguments&.arguments || []
  end
  private_class_method :switches_in, :children_switches, :owner_switch?, :literal_owner_hash?, :literal_hash?,
                       :ownership_receiver?, :owner_column?, :literal_column?, :arguments
end
