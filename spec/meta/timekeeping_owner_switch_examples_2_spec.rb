# frozen_string_literal: true

require "rails_helper"

RSpec.describe TimekeepingOwnerSwitchExamples do
  context "more tests 2" do
    # "Every example in #404's listed spec files whose own subject switches the Timekeeping owner is tagged `:switches_owner`, so `bin/timekeeping-demo regression` runs it once outside the three-state run."
    # A read of owner must not hide a later write in the same example, and must not be reported itself.
    it "flags an owner write that follows a read-only owner match in the same untagged example" do
      source = <<~RUBY
        RSpec.describe "entries" do
          it "reads then switches" do
            expect(TimekeepingOwnership.current).to have_attributes(owner: "monolith")
            expect(TimekeepingOwnership.current.attributes).to include("owner" => "monolith")
            TimekeepingOwnership.current.update!(owner: "timekeeping")
          end
        end
      RUBY

      violations = described_class.untagged_switches("spec/models/timesheet_entry_spec.rb", source)

      expect(violations.map(&:line)).to eq([5])
      expect(violations.map(&:path)).to eq(["spec/models/timesheet_entry_spec.rb"])
    end
  end

  context "more tests 3" do
    # "Every example in #404's listed spec files whose own subject switches the Timekeeping owner is tagged `:switches_owner`, so `bin/timekeeping-demo regression` runs it once outside the three-state run."
    # Shared setup is not an example's own subject; the same write inside the example body is.
    it "flags the example body but not the before hook when both write monolith_store" do
      source = <<~RUBY
        RSpec.describe "bulk" do
          before do
            TimekeepingOwnership.current.update_columns(monolith_store: "prepared")
          end

          it "keeps setup only" do
            expect(1).to eq(1)
          end

          it "switches inside its own body" do
            ownership = TimekeepingOwnership.current
            ownership.monolith_store = "legacy"
            ownership.save!
          end
        end
      RUBY

      violations = described_class.untagged_switches("spec/requests/api/v1/timesheet_entries/bulk_actions/update_spec.rb", source)

      # Line 12 is the monolith_store write, the call a violation is reported at.
      expect(violations.map(&:line)).to eq([12])
    end
  end

  context "more tests 4" do
    # "Every example in #404's listed spec files whose own subject switches the Timekeeping owner is tagged `:switches_owner`, so `bin/timekeeping-demo regression` runs it once outside the three-state run."
    # A generation bump does not switch the owner, but it must not mask an owner key written in the same call.
    it "flags update_columns that sets owner beside generation while a generation-only write stays unflagged" do
      source = <<~RUBY
        RSpec.describe "import" do
          it "bumps generation only" do
            TimekeepingOwnership.current.update_columns(generation: 3)
            TimekeepingOwnership.current.update_columns(handoff_step: "close_admission")
          end

          it "bumps generation and owner" do
            TimekeepingOwnership.current.update_columns(generation: 4, owner: "timekeeping")
          end
        end
      RUBY

      violations = described_class.untagged_switches("spec/services/imports/harvest_time_entries_importer_spec.rb", source)

      # Line 8 is the update_columns call that writes owner.
      expect(violations.map(&:line)).to eq([8])
    end
  end

  context "more tests 5" do
    # "Every example in #404's listed spec files whose own subject switches the Timekeeping owner is tagged `:switches_owner`, so `bin/timekeeping-demo regression` runs it once outside the three-state run."
    # A recovered parse tree could drop the switching example and report nothing, so a broken file must raise.
    it "raises on a source that does not parse even when it holds an untagged owner switch" do
      source = <<~RUBY
        RSpec.describe "agent" do
          it "switches" do
            TimekeepingOwnerState.apply!("rollback"
          end
        end
      RUBY

      expect { described_class.untagged_switches("spec/requests/api/v1/agent/timesheet_entries/create_spec.rb", source) }
        .to raise_error(ArgumentError)
    end
  end

  context "more tests 6" do
    # "Every example in #404's listed spec files whose own subject switches the Timekeeping owner is tagged `:switches_owner`, so `bin/timekeeping-demo regression` runs it once outside the three-state run."
    # A missing, misspelled or extra path would let the scan pass without reading the files the rule covers.
    it "lists exactly the thirteen #404 files, each existing, with no invoice or report spec" do
      expected = %w[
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
      ]

      expect(described_class::SPECS).to be_frozen
      expect(described_class::SPECS).to match_array(expected)
      expect(described_class::SPECS.uniq.size).to eq(13)
      described_class::SPECS.each { |path| expect(Rails.root.join(path)).to exist }
    end
  end
end
