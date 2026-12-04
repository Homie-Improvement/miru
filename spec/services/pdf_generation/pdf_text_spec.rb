# frozen_string_literal: true

require "rails_helper"

RSpec.describe PdfGeneration::PdfText do
  context "more tests 2" do
    # "The money check reads the totals from the rendered invoice PDF (the document a client receives), before and after each transfer (cutover, rollback, re-cutover), as AC2 and section 10.4 ask."
    it "extract returns the text lines printed in the PDF bytes, in page order" do
      printed_lines = ["Sub Total $100.00", "Total Due $108.75"]
      content = printed_lines.each_with_index.map { |line, index| "BT /F1 12 Tf 72 #{720 - (index * 40)} Td (#{line}) Tj ET" }.join("\n")
      objects = [
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Contents 4 0 R /Resources << /Font << /F1 5 0 R >> >> >>",
        "<< /Length #{content.bytesize} >>\nstream\n#{content}\nendstream",
        "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>"
      ]
      pdf = +"%PDF-1.4\n"
      offsets = objects.each_with_index.map do |object, index|
        offset = pdf.bytesize
        pdf << "#{index + 1} 0 obj\n#{object}\nendobj\n"
        offset
      end
      xref_offset = pdf.bytesize
      pdf << "xref\n0 #{objects.size + 1}\n0000000000 65535 f \n"
      offsets.each { |offset| pdf << format("%010d 00000 n \n", offset) }
      pdf << "trailer\n<< /Size #{objects.size + 1} /Root 1 0 R >>\nstartxref\n#{xref_offset}\n%%EOF\n"

      text = described_class.extract(pdf.b)

      lines = text.lines.map(&:squish).reject(&:empty?)
      expect(lines).to include("Sub Total $100.00", "Total Due $108.75")
      expect(lines.index("Sub Total $100.00")).to be < lines.index("Total Due $108.75")
    end
  end

  context "more tests 3" do
    # Empty text would read as "no totals printed"; an unreadable document must stop the check, not pass it.
    it "extract raises for bytes that are not a PDF instead of returning empty text" do
      expect { described_class.extract("<html><body>Total Due $1.00</body></html>") }.to raise_error(StandardError)
    end
  end
end
