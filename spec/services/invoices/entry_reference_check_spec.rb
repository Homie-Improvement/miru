# frozen_string_literal: true

require "rails_helper"

RSpec.describe Invoices::EntryReferenceCheck do
  # docs/architecture/timekeeping-soa.md section 3.3: "a new entry can be invoiced
  # before the projection holds its row". After a rollback the prepared store's
  # outbox feeds that projection through the relay (section 10.1), so the
  # prepared owner's prepare answer decides, as Timekeeping's does (#652).
  it "keeps the projection check for the legacy store while the timekeeping and prepared owners check the prepare response" do
    expect(described_class.source_for(:legacy)).to eq(:projection)
    expect(described_class.source_for(:prepared)).to eq(:prepare_response)
    expect(described_class.source_for(:timekeeping)).to eq(:prepare_response)
    expect { described_class.source_for(:unknown) }.to raise_error(StandardError)
  end
end
