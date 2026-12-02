# frozen_string_literal: true

require "rails_helper"

RSpec.describe Invoices::OperationErrors::PrepareRetryable do
  it "PrepareRetryable raised without a message carries DEFAULT_REASON prepare_retryable as its message" do
    expect(described_class::DEFAULT_REASON).to eq("prepare_retryable")
    expect(described_class.new.message).to eq(described_class::DEFAULT_REASON)
    expect(described_class.new("claim_lock_busy").message).to eq("claim_lock_busy")
  end

  context "when the error is ReconciliationRequired" do
    it "ReconciliationRequired is a StandardError outside Retryable while IntentNotPending and AdapterNotAvailable stay Retryable" do
      error = Invoices::OperationErrors::ReconciliationRequired.new

      expect(error).to be_a(StandardError)
      expect(error).not_to be_a(Invoices::OperationErrors::Retryable)
      expect(error.message).to eq("reconciliation_required")
      expect(Invoices::OperationErrors::IntentNotPending.new).to be_a(Invoices::OperationErrors::Retryable)
      expect(Invoices::OperationErrors::AdapterNotAvailable.new).to be_a(Invoices::OperationErrors::Retryable)
    end
  end

  context "more tests 2" do
    it "SaveFailed is a StandardError outside Retryable whose default message is save_failed" do
      error = Invoices::OperationErrors::SaveFailed.new

      expect(error).to be_a(StandardError)
      expect(error).not_to be_a(Invoices::OperationErrors::Retryable)
      expect(error).not_to be_a(Invoices::OperationErrors::ReconciliationRequired)
      expect(error).not_to be_a(Invoices::OperationErrors::Refused)
      expect(error.message).to eq("save_failed")
    end
  end
end
