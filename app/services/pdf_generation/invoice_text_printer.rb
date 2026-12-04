# frozen_string_literal: true

module PdfGeneration
  # Prints invoices the way a client receives them and returns the text of
  # each PDF. All invoices printed through one printer share one browser, so
  # a snapshot of many invoices pays for one browser launch, not one each.
  class InvoiceTextPrinter
    # Yields a printer and quits its browser when the block returns.
    def self.open
      BaseService.with_browser { |browser| yield new(browser) }
    end

    def initialize(browser)
      @browser = browser
    end

    def call(invoice)
      PdfText.extract(InvoiceService.new(invoice).print_in(browser))
    end

    private

      attr_reader :browser
  end
end
