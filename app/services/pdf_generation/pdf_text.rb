# frozen_string_literal: true

require "pdf-reader"

module PdfGeneration
  # The text a generated PDF shows, page by page. Only this class talks to the
  # PDF parsing gem, so the rest of the code depends on PdfText alone.
  class PdfText
    # Raised when the bytes cannot be read as a PDF. Returning an empty text
    # instead would make every printed value look absent rather than unread.
    class UnreadablePdf < StandardError; end

    def self.extract(pdf_bytes)
      reader = PDF::Reader.new(StringIO.new(pdf_bytes))
      reader.pages.map(&:text).join("\n")
    rescue PDF::Reader::MalformedPDFError, PDF::Reader::UnsupportedFeatureError => e
      raise UnreadablePdf, "cannot read the PDF text: #{e.message}"
    end
  end
end
