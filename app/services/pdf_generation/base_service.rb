# frozen_string_literal: true

module PdfGeneration
  class BaseService < ApplicationService
    attr_reader :html_content, :options

    def initialize(html_content, options = {})
      @html_content = html_content
      @options = default_options.deep_merge(options)
    end

    # Starts one browser for printing several documents, since each browser
    # launch takes seconds. Browser settings do not depend on the document.
    def self.with_browser(&)
      new("").with_browser(&)
    end

    def process
      generate_pdf
    end

    # Yields a browser started with the settings process uses, and quits it afterwards.
    def with_browser
      browser = create_browser
      yield browser
    ensure
      browser&.quit
    end

    # Prints this document in a browser the caller started and will quit.
    def print_in(browser)
      require "base64"

      load_html_in_browser(browser)
      Base64.decode64(browser.pdf(**pdf_options))
    end

    private

      def generate_pdf
        with_browser { |browser| print_in(browser) }
      end

      def create_browser
        opts = {
          headless: true,
          timeout: 30,
          process_timeout: ferrum_process_timeout,
          browser_options: browser_options
        }

        # Allow overriding the Chrome/Chromium path via ENV for portability
        browser_path = [
          ENV["BROWSER_PATH"],
          ENV["FERRUM_BROWSER_PATH"],
          ENV["GOOGLE_CHROME_SHIM"],
          ENV["CHROME_PATH"]
        ].find(&:present?)

        if browser_path
          opts[:browser_path] = browser_path
        end

        Ferrum::Browser.new(**opts)
      end

      def ferrum_process_timeout
        configured_timeout = ENV["FERRUM_PROCESS_TIMEOUT"]
        parsed_timeout = configured_timeout.to_i
        return parsed_timeout if configured_timeout.present? && parsed_timeout.positive?

        running_in_parallel_tests? || ENV["CI"].present? ? 30 : 10
      end

      def running_in_parallel_tests?
        ENV.key?("TEST_ENV_NUMBER")
      end

      def browser_options
        {
          "no-sandbox": nil,
          "disable-gpu": nil,
          "disable-dev-shm-usage": nil,
          "disable-setuid-sandbox": nil
        }
      end

      def load_html_in_browser(browser)
        html_data_url = "data:text/html;charset=utf-8," + ERB::Util.url_encode(html_content)
        browser.go_to(html_data_url)
        browser.network.wait_for_idle
      end

      def pdf_options
        # Ferrum uses format as a symbol
        opts = {
          format: options[:format].to_sym,
          landscape: options[:landscape],
          margin: options[:margin],
          print_background: options[:print_background],
          display_header_footer: options[:display_header_footer],
          header_template: options[:header_template],
          footer_template: options[:footer_template],
          prefer_css_page_size: options[:prefer_css_page_size],
          scale: options[:scale],
          page_ranges: options[:page_ranges]
        }

        opts.compact
      end

      def default_options
        {
          format: "A4",
          landscape: false,
          margin: {
            top: 36,
            bottom: 36,
            left: 36,
            right: 36
          },
          print_background: true,
          display_header_footer: false,
          prefer_css_page_size: true,
          scale: 1
        }
      end
  end
end
