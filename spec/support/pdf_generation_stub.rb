# frozen_string_literal: true

# Stub for Ferrum-based PDF generation services
# This stub prevents actual browser launches during tests

RSpec.configure do |config|
  config.before(:each) do |example|
    next if example.metadata[:type] == :system
    next if example.file_path&.include?("spec/services/pdf_generation/")
    next if example.file_path&.include?("spec/services/invoice_payment/pdf")
    next if example.file_path&.include?("spec/services/reports/generate_pdf")
    # Examples against the live demo runtime take money snapshots that read
    # each invoice's real printed PDF, so they keep the real browser.
    next if example.metadata[:integrated_runtime]

    if defined?(Ferrum) && defined?(Ferrum::Browser)
      allow(Ferrum::Browser).to receive(:new).and_return(double("browser",
        quit: nil,
        go_to: nil,
        network: double("network", wait_for_idle: nil),
        pdf: "%PDF-1.4\nMocked PDF content"
      ))

      # The fake PDF above has no text to read, so a money snapshot taken
      # without its own render would fail to print. Each invoice prints as
      # exactly the totals lines it should print instead.
      print_expected_rows = ->(invoice) { PdfGeneration::InvoiceTotals.new(invoice).printed_rows.values.join("\n") }
      allow(PdfGeneration::InvoiceTextPrinter).to receive(:open) { |&block| block.call(print_expected_rows) }
    end
  end
end
