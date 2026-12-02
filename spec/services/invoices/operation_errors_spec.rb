# frozen_string_literal: true

require "rails_helper"

RSpec.describe Invoices::OperationErrors::PrepareRetryable do
  it "PrepareRetryable raised without a message carries DEFAULT_REASON prepare_retryable as its message" do
    expect(described_class::DEFAULT_REASON).to eq("prepare_retryable")
    expect(described_class.new.message).to eq(described_class::DEFAULT_REASON)
    expect(described_class.new("claim_lock_busy").message).to eq("claim_lock_busy")
  end

  context "more tests 2" do
    it "ReconciliationRequired is a StandardError outside Retryable while IntentNotPending and AdapterNotAvailable stay Retryable" do
      error = Invoices::OperationErrors::ReconciliationRequired.new

      expect(error).to be_a(StandardError)
      expect(error).not_to be_a(Invoices::OperationErrors::Retryable)
      expect(error.message).to eq("reconciliation_required")
      expect(Invoices::OperationErrors::IntentNotPending.new).to be_a(Invoices::OperationErrors::Retryable)
      expect(Invoices::OperationErrors::AdapterNotAvailable.new).to be_a(Invoices::OperationErrors::Retryable)
    end
  end

  context "more tests 3" do
    it "ReconciliationRequired escapes a rescue of Retryable so a retry path cannot swallow it" do
      caught_by_retry_path = false

      # "the answer for `ReconciliationRequired` does not tell the caller to simply retry"
      expect do
        raise Invoices::OperationErrors::ReconciliationRequired
      rescue Invoices::OperationErrors::Retryable
        caught_by_retry_path = true
      end.to raise_error(Invoices::OperationErrors::ReconciliationRequired, "reconciliation_required")

      expect(caught_by_retry_path).to be(false)
      expect(Invoices::OperationErrors::ReconciliationRequired.new).to be_a(StandardError)
    end
  end
end
