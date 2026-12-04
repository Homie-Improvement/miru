# frozen_string_literal: true

require "rails_helper"

RSpec.describe PdfGeneration::PdfText do
  context "more tests 2" do
    # Bytes that are not a PDF must never read as an empty or partial text: an
    # empty text would make every printed total read as missing in a way a caller
    # could mistake for a successful read, so the extraction has to fail loudly.
    it "raises instead of returning text when the bytes are not a PDF" do
      not_a_pdf = "<html><body><span class=\"totals-grand-value\">$100.00</span></body></html>".b

      expect { described_class.extract(not_a_pdf) }.to raise_error(described_class::UnreadablePdf, /cannot read the PDF text/)
    end
  end

  context "more tests 3" do
    # "The money check reads the totals from the rendered invoice PDF (the document a client receives), before and after each transfer (cutover, rollback, re-cutover), as AC2 and section 10.4 ask."
    it "extracts only the text the printed PDF shows, leaving out text hidden by CSS" do
      html = <<~HTML
        <html><body>
          <span class="totals-grand-value"><span style="display:none">$999.00</span>$560.00</span>
        </body></html>
      HTML
      pdf = PdfGeneration::BaseService.new(html).process

      text = described_class.extract(pdf)

      expect(text).to be_a(String)
      expect(text).to include("$560.00")
      expect(text).not_to include("$999.00")
    end
  end
end
