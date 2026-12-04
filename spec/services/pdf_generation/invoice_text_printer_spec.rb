# frozen_string_literal: true

require "rails_helper"

RSpec.describe PdfGeneration::InvoiceTextPrinter do
  it "prints every invoice in one browser and quits it once the block returns" do
    browser = double("browser", go_to: nil, network: double("network", wait_for_idle: nil), quit: nil)
    allow(browser).to receive(:pdf).and_return(Base64.encode64("first pdf"), Base64.encode64("second pdf"))
    allow(Ferrum::Browser).to receive(:new).and_return(browser)
    allow(PdfGeneration::PdfText).to receive(:extract) { |pdf_bytes| "text of #{pdf_bytes}" }
    invoices = create_list(:invoice, 2)

    texts = described_class.open { |printer| invoices.map { |invoice| printer.call(invoice) } }

    expect(texts).to eq(["text of first pdf", "text of second pdf"])
    expect(Ferrum::Browser).to have_received(:new).once
    expect(browser).to have_received(:quit).once
  end

  it "quits the browser when printing an invoice raises" do
    browser = double("browser", network: double("network", wait_for_idle: nil), quit: nil)
    allow(browser).to receive(:go_to).and_raise(Ferrum::Error, "browser crashed")
    allow(Ferrum::Browser).to receive(:new).and_return(browser)
    invoice = create(:invoice)

    expect { described_class.open { |printer| printer.call(invoice) } }.to raise_error(Ferrum::Error, "browser crashed")
    expect(browser).to have_received(:quit).once
  end
end
