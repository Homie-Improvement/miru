# frozen_string_literal: true

require "rails_helper"

RSpec.describe Invoices::OperationErrors::PrepareRetryable do
  it "PrepareRetryable raised without a message carries DEFAULT_REASON prepare_retryable as its message" do
    expect(described_class::DEFAULT_REASON).to eq("prepare_retryable")
    expect(described_class.new.message).to eq(described_class::DEFAULT_REASON)
    expect(described_class.new("claim_lock_busy").message).to eq("claim_lock_busy")
  end
end
