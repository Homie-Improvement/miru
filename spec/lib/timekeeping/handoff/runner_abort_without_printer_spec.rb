# frozen_string_literal: true

require "rails_helper"
require "tmpdir"

# The money snapshot prints every invoice, so it needs a working browser. An
# abort must still reopen billing writes when printing is unavailable.
RSpec.describe Timekeeping::Handoff::Runner, :two_tenant_seed, :seeded_without_transaction do
  it "aborts a handoff after close admission while invoice printing is unavailable" do
    TimekeepingOwnership.ensure_initial!
    owners = TimekeepingHandoffFakes.owners(
      timekeeping: TimekeepingHandoffFakes::InMemoryTimekeepingStore.new, settle: nil, relay: false
    )
    allow(PdfGeneration::InvoiceTextPrinter).to receive(:open).and_raise(IOError, "printer unavailable")

    Dir.mktmpdir do |report_root|
      expect do
        described_class.run(direction: :cutover, owners:, report_root:,
          observer: TimekeepingHandoffHooks::Interrupt.new(at: :after_close_admission))
      end.to raise_error(TimekeepingHandoffHooks::Interrupted)
      expect(TimekeepingOwnership.current.handoff_step).to eq("close_admission")

      expect do
        described_class.run(direction: :cutover, abort: true, owners:, report_root:)
      end.not_to raise_error
      expect(TimekeepingOwnership.current.handoff_step).to be_nil
      expect(TimekeepingOwnership.current.owner).to eq("monolith")
    end
  end
end
