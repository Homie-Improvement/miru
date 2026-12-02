# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Invoice and report section 12.1 regression specs" do
  context "more tests 2" do
    it "every example in the invoice and report regression specs checks its owner state with expect_owner_state!" do
      files = %w[
        spec/requests/api/v1/invoices/create_spec.rb
        spec/models/invoice_spec.rb
        spec/models/invoice_line_item_spec.rb
        spec/requests/api/v1/invoices/send_invoice_spec.rb
        spec/services/reports/time_entries/download_service_spec.rb
        spec/services/reports/time_entries/filter_service_spec.rb
        spec/services/reports/time_entries/group_by_spec.rb
        spec/services/reports/time_entries/result_spec.rb
        spec/services/analytics/team_productivity_analytics_spec.rb
        spec/services/metrics/data_builder_spec.rb
        spec/characterization/invoice_entry_locking_spec.rb
        spec/characterization/entry_lookups_and_pdf_totals_spec.rb
      ]
      # Named examples (`it "..."`, `it("...")`) and unnamed ones (`it { ... }`, `it do`) alike.
      example_start = /^\s*it(\s*[("'{]|\s+do\b)/

      missing = files.flat_map do |path|
        lines = Rails.root.join(path).read.lines
        starts = lines.each_index.select { |index| lines[index].match?(example_start) }
        starts.each_with_index.filter_map do |start, position|
          body = lines[start...(starts[position + 1] || lines.size)].join
          "#{path}:#{start + 1}" unless body.include?("expect_owner_state!")
        end
      end

      # "Each regression example calls `expect_owner_state!` right before the operation it proves."
      expect(missing).to eq([])
    end
  end

  context "more tests 3" do
    it "the invoice and report regression specs no longer save or read entry locks straight from timesheet_entries and never build the fake" do
      files = %w[
        spec/requests/api/v1/invoices/create_spec.rb
        spec/models/invoice_spec.rb
        spec/models/invoice_line_item_spec.rb
        spec/requests/api/v1/invoices/send_invoice_spec.rb
        spec/system/invoices/send_invoice_spec.rb
        spec/characterization/invoice_entry_locking_spec.rb
        spec/characterization/entry_lookups_and_pdf_totals_spec.rb
      ]
      # "Many listed specs save `TimesheetEntry` rows directly, which only fills the legacy store."
      # "Adapt only the assertions that read a store directly. The behaviour they pin stays the same."
      store_direct = [
        /create(_list)?\(\s*:timesheet_entry\b/,
        /update_all\(\s*locked:/,
        /update_columns\(\s*locked:/,
        /\.reload\.locked/,
        /TimesheetEntry\.find\([^)]*\)\.locked/
      ]
      # "In the timekeeping state, no example in the regression list reaches FakeTimekeeping"
      fake_use = /FakeTimekeeping|FakeEntryApiClient|fake_timekeeping/

      offending = files.flat_map do |path|
        Rails.root.join(path).read.lines.each_with_index.filter_map do |line, index|
          next if line.lstrip.start_with?("#")

          "#{path}:#{index + 1}" if store_direct.any? { |pattern| line.match?(pattern) } || line.match?(fake_use)
        end
      end

      expect(offending).to eq([])
      lock_readers = files.select { |path| Rails.root.join(path).read.match?(/\blocked\b/) }
      expect(lock_readers).to all(satisfy { |path| Rails.root.join(path).read.include?("owned_entr") })
    end
  end
end
