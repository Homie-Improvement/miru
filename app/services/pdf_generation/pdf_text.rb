# frozen_string_literal: true

module PdfGeneration
  # The text a generated PDF prints, page by page, with each printed line on a
  # line of its own. It wraps the PDF reader gem so the rest of the code does
  # not depend on it.
  module PdfText
    # Raised when the bytes are not a PDF the reader can open. Returning empty
    # text instead would read as "nothing printed" rather than as a failure.
    class Unreadable < StandardError; end

    module_function

    def extract(pdf_bytes)
      reader = PDF::Reader.new(StringIO.new(pdf_bytes))
      reader.pages.map(&:text).join("\n")
    rescue PDF::Reader::MalformedPDFError, PDF::Reader::UnsupportedFeatureError => error
      raise Unreadable, "the PDF cannot be read: #{error.message}"
    end
  end
end
