# frozen_string_literal: true

require "rails_helper"

RSpec.describe "TimekeepingOwnerSwitchExamples" do
  context "more tests 10" do
    it "lists exactly the thirteen entry-side spec files as a frozen array" do
      specs = TimekeepingOwnerSwitchExamples::SPECS

      expect(specs).to be_frozen
      expect(specs).to contain_exactly(
        "spec/models/timesheet_entry_spec.rb",
        "spec/policies/timesheet_entry_policy_spec.rb",
        "spec/requests/api/v1/timesheet_entries/bulk_actions/update_spec.rb",
        "spec/requests/api/v1/timesheet_entries/bulk_actions/destroy_spec.rb",
        "spec/requests/api/v1/timesheet_entry/index_spec.rb",
        "spec/requests/api/v1/cli/timesheet_entries/create_spec.rb",
        "spec/requests/api/v1/cli/timesheet_entries/update_spec.rb",
        "spec/requests/api/v1/cli/timesheet_entries/destroy_spec.rb",
        "spec/mcp/tools/write_tools_spec.rb",
        "spec/mcp/idempotency_store_spec.rb",
        "spec/requests/api/v1/agent/timesheet_entries/create_spec.rb",
        "spec/services/imports/harvest_time_entries_importer_spec.rb",
        "spec/characterization/timesheet_entry_rules_spec.rb"
      )
    end
  end

  context "more tests 11" do
    # "Every example in #404's listed spec files whose own subject switches the Timekeeping owner is tagged `:switches_owner`, so `bin/timekeeping-demo regression` runs it once outside the three-state run."
    it "finds no untagged owner switch in any of the listed entry-side spec files" do
      violations = TimekeepingOwnerSwitchExamples::SPECS.flat_map do |path|
        full_path = Rails.root.join(path)
        expect(File.file?(full_path)).to be(true), "#{path} is listed but missing"
        TimekeepingOwnerSwitchExamples.untagged_switches(path, File.read(full_path))
      end

      expect(violations).to eq([])
    end
  end

  context "more tests 12" do
    it "flags an untagged example that writes owner or monolith_store or applies an ownership state" do
      source = <<~RUBY
        RSpec.describe "entries" do
          it "hands over to timekeeping" do
            TimekeepingOwnership.current.update!(owner: "timekeeping")
          end

          it "moves to the prepared store" do
            ownership = TimekeepingOwnership.current
            ownership.monolith_store = "prepared"
            ownership.save!
          end

          it "rolls back" do
            TimekeepingOwnerState.apply!("rollback")
          end
        end
      RUBY

      violations = TimekeepingOwnerSwitchExamples.untagged_switches("spec/models/example_spec.rb", source)

      expect(violations.map(&:path).uniq).to eq(["spec/models/example_spec.rb"])
      expect(violations.map(&:line)).to contain_exactly(3, 8, 13)
    end
  end

  context "more tests 13" do
    it "accepts an owner switch tagged switches_owner on the example or an enclosing group" do
      source = <<~RUBY
        RSpec.describe "entries" do
          it "hands over to timekeeping", :switches_owner do
            TimekeepingOwnership.current.update!(owner: "timekeeping")
          end

          context "after a handoff", :switches_owner do
            it "rolls back" do
              TimekeepingOwnership.current.update_columns(owner: "monolith", monolith_store: "legacy")
            end
          end
        end
      RUBY

      expect(TimekeepingOwnerSwitchExamples.untagged_switches("spec/models/example_spec.rb", source)).to eq([])
    end
  end

  context "more tests 14" do
    it "does not flag owner reads, generation or handoff_step writes, or owner writes in a before hook" do
      source = <<~RUBY
        RSpec.describe "imports" do
          before do
            TimekeepingOwnership.current.update!(owner: "timekeeping")
          end

          it "reads the owner" do
            expect(TimekeepingOwnership.current).to have_attributes(owner: "timekeeping")
            expect(TimekeepingOwnership.current.attributes.symbolize_keys).to include(owner: "timekeeping")
          end

          it "bumps the generation mid-import" do
            TimekeepingOwnership.current.update_columns(generation: 3)
            TimekeepingOwnership.current.increment!(:generation)
          end

          it "starts closing admission" do
            TimekeepingOwnership.current.update_columns(handoff_step: "close_admission")
          end
        end
      RUBY

      expect(TimekeepingOwnerSwitchExamples.untagged_switches("spec/services/example_spec.rb", source)).to eq([])
    end
  end

  context "more tests 15" do
    it "raises ArgumentError when a spec source does not parse" do
      source = <<~RUBY
        RSpec.describe "entries" do
          it "hands over to timekeeping" do
            TimekeepingOwnership.current.update!(owner: "timekeeping"
          end
      RUBY

      expect { TimekeepingOwnerSwitchExamples.untagged_switches("spec/models/example_spec.rb", source) }
        .to raise_error(ArgumentError)
    end
  end

  context "more tests 16" do
    it "lists exactly the thirteen entry-side spec files, frozen" do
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

      specs = TimekeepingOwnerSwitchExamples::SPECS

      expect(specs).to be_frozen
      expect(specs).to match_array(expected)
      expect(specs.size).to eq(13)
    end
  end

  context "more tests 17" do
    # "Every example in #404's listed spec files whose own subject switches the Timekeeping owner is tagged `:switches_owner`, so `bin/timekeeping-demo regression` runs it once outside the three-state run."
    it "finds no untagged owner switch in any of the listed entry-side spec files" do
      violations = TimekeepingOwnerSwitchExamples::SPECS.flat_map do |path|
        full_path = Rails.root.join(path)
        expect(File.file?(full_path)).to be(true), "#{path} is listed but missing"
        TimekeepingOwnerSwitchExamples.untagged_switches(path, File.read(full_path))
      end

      expect(violations).to eq([])
    end
  end

  context "more tests 18" do
    it "flags an untagged example whose own body writes owner, monolith_store or applies an ownership state" do
      source = <<~RUBY
        RSpec.describe "entries" do
          it "hands entries to timekeeping" do
            TimekeepingOwnership.current.update!(owner: "timekeeping")
          end

          it "moves the monolith store" do
            ownership = TimekeepingOwnership.current
            ownership.monolith_store = "prepared"
            ownership.save!
          end

          it "rolls back" do
            TimekeepingOwnerState.apply!("rollback")
          end

          it "writes columns directly" do
            TimekeepingOwnership.current.update_columns(monolith_store: "legacy")
          end
        end
      RUBY

      violations = TimekeepingOwnerSwitchExamples.untagged_switches("spec/example_spec.rb", source)

      expect(violations.map(&:path).uniq).to eq(["spec/example_spec.rb"])
      expect(violations.map(&:line)).to contain_exactly(3, 8, 13, 17)
    end
  end

  context "more tests 19" do
    it "accepts an owner switch tagged switches_owner on the example or an enclosing group" do
      source = <<~RUBY
        RSpec.describe "entries" do
          it "hands entries to timekeeping", :switches_owner do
            TimekeepingOwnership.current.update!(owner: "timekeeping")
          end

          context "switching", :switches_owner do
            it "rolls back" do
              TimekeepingOwnerState.apply!("rollback")
            end
          end

          it "switches with hash metadata", switches_owner: true do
            TimekeepingOwnership.current.update!(owner: "monolith")
          end
        end
      RUBY

      expect(TimekeepingOwnerSwitchExamples.untagged_switches("spec/example_spec.rb", source)).to eq([])
    end
  end

  context "more tests 20" do
    it "does not flag owner reads, generation or handoff_step writes, or owner writes in shared hooks" do
      source = <<~RUBY
        RSpec.describe "importer" do
          before do
            TimekeepingOwnership.current.update!(owner: "timekeeping")
            TimekeepingOwnerState.apply!("timekeeping")
          end

          it "reads the owner" do
            expect(TimekeepingOwnership.current).to have_attributes(owner: "timekeeping")
            expect(TimekeepingOwnership.current.attributes.symbolize_keys).to include(owner: "timekeeping")
          end

          it "bumps the generation mid-import" do
            TimekeepingOwnership.current.update_columns(generation: 3)
            TimekeepingOwnership.current.increment!(:generation)
          end

          it "closes admission" do
            TimekeepingOwnership.current.update_columns(handoff_step: "close_admission")
          end
        end
      RUBY

      expect(TimekeepingOwnerSwitchExamples.untagged_switches("spec/example_spec.rb", source)).to eq([])
    end
  end

  context "more tests 21" do
    it "raises ArgumentError for spec source that does not parse" do
      source = <<~RUBY
        RSpec.describe "entries" do
          it "hands entries to timekeeping" do
            TimekeepingOwnership.current.update!(owner: "timekeeping"
          end
        end
      RUBY

      expect { TimekeepingOwnerSwitchExamples.untagged_switches("spec/example_spec.rb", source) }
        .to raise_error(ArgumentError)
    end
  end
end
