# frozen_string_literal: true

# Stub for Ferrum-based PDF generation services
# This stub prevents actual browser launches during tests

# Specs that must print real PDFs. A handoff checks the totals every invoice
# PDF prints (Timekeeping::PrintedTotalsCheck) before it flips ownership, so a
# handoff spec given the fake PDF below would fail on unreadable PDF text.
REAL_PDF_SPEC_PATHS = %w[
  spec/services/pdf_generation/
  spec/services/invoice_payment/pdf
  spec/services/reports/generate_pdf
  spec/services/timekeeping/printed_totals_check_spec.rb
  spec/services/timekeeping/financial_snapshot_spec.rb
  spec/lib/timekeeping/handoff/
  spec/integration/timekeeping/
  spec/e2e/timekeeping/
].freeze

RSpec.configure do |config|
  config.before(:each) do |example|
    next if example.metadata[:type] == :system
    next if REAL_PDF_SPEC_PATHS.any? { |path| example.file_path&.include?(path) }

    if defined?(Ferrum) && defined?(Ferrum::Browser)
      allow(Ferrum::Browser).to receive(:new).and_return(double("browser",
        quit: nil,
        go_to: nil,
        network: double("network", wait_for_idle: nil),
        pdf: "%PDF-1.4\nMocked PDF content"
      ))
    end
  end
end
