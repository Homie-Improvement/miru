# frozen_string_literal: true

require "rails_helper"

# "Every example in #404's listed spec files whose own subject switches the Timekeeping owner is tagged
# `:switches_owner`, so `bin/timekeeping-demo regression` runs it once outside the three-state run."
RSpec.describe TimekeepingOwnerSwitchExamples do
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

  it "finds no untagged owner switch in any of the listed entry-side spec files" do
    violations = described_class::SPECS.flat_map do |path|
      full_path = Rails.root.join(path)
      expect(File.file?(full_path)).to be(true), "#{path} is listed but missing"
      described_class.untagged_switches(path, File.read(full_path))
    end

    expect(violations).to eq([])
  end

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

    violations = described_class.untagged_switches("spec/example_spec.rb", source)

    expect(violations.map(&:path).uniq).to eq(["spec/example_spec.rb"])
    expect(violations.map(&:line)).to contain_exactly(3, 8, 13, 17)
  end

  it "flags owner writes made through update_attribute, assign_attributes, update_all and create!" do
    source = <<~RUBY
      RSpec.describe "entries" do
        it "writes through other ActiveRecord methods" do
          TimekeepingOwnership.current.update_attribute(:owner, "timekeeping")
          TimekeepingOwnership.current.assign_attributes(monolith_store: "prepared")
          TimekeepingOwnership.update_all(owner: "monolith")
          TimekeepingOwnership.create!(owner: "timekeeping", generation: 1)
          TimekeepingOwnership.current.update_attribute(:generation, 2)
        end
      end
    RUBY

    violations = described_class.untagged_switches("spec/example_spec.rb", source)

    expect(violations.map(&:line)).to eq([3, 4, 5, 6])
  end

  it "flags ownership-row writes whose columns are not literal, but not other models' opaque writes" do
    source = <<~RUBY
      RSpec.describe "entries" do
        it "writes ownership columns it cannot read from source" do
          TimekeepingOwnership.current.update_columns(**ownership, handoff_step: nil)
          TimekeepingOwnership.update_all(columns)
          TimekeepingOwnership.current.update_column(column, "timekeeping")
          entry.update!(params)
          TimekeepingOwnership.current.update_columns(generation: 3, handoff_step: nil)
        end
      end
    RUBY

    violations = described_class.untagged_switches("spec/example_spec.rb", source)

    expect(violations.map(&:line)).to eq([3, 4, 5])
  end

  it "does not flag owner writes on records other than the ownership row" do
    source = <<~RUBY
      RSpec.describe "entries" do
        it "updates unrelated records" do
          project.update!(owner: user)
          unrelated = Struct.new(:owner).new
          unrelated.owner = "someone"
          client.update_column(:owner, user)
        end
      end
    RUBY

    expect(described_class.untagged_switches("spec/example_spec.rb", source)).to eq([])
  end

  it "flags switches in an untagged nested group and where switches_owner: false overrides a tagged group" do
    source = <<~RUBY
      RSpec.describe "entries" do
        context "nested without the tag" do
          it "hands entries to timekeeping" do
            TimekeepingOwnership.current.update!(owner: "timekeeping")
          end
        end

        context "switching", :switches_owner do
          it "rolls back" do
            TimekeepingOwnerState.apply!("rollback")
          end

          it "opts out of the group tag", switches_owner: false do
            TimekeepingOwnership.current.update_columns(monolith_store: "legacy")
          end
        end
      end
    RUBY

    violations = described_class.untagged_switches("spec/example_spec.rb", source)

    expect(violations.map(&:line)).to eq([4, 14])
  end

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

          it "writes both owner columns" do
            TimekeepingOwnership.current.update_columns(owner: "monolith", monolith_store: "legacy")
          end
        end

        it "switches with hash metadata", switches_owner: true do
          TimekeepingOwnership.current.update!(owner: "monolith")
        end
      end
    RUBY

    expect(described_class.untagged_switches("spec/example_spec.rb", source)).to eq([])
  end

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

    expect(described_class.untagged_switches("spec/example_spec.rb", source)).to eq([])
  end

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
