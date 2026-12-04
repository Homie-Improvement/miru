# frozen_string_literal: true

module PdfGeneration
  # Reads the totals block of an invoice PDF's text: the lines from the
  # sub-total line to the total-due line, each kept whole as "label value"
  # with runs of whitespace collapsed.
  #
  # Rows are named after the expected rows (InvoiceTotals#printed_rows): the
  # first line is :sub_total, the total-due line is :total, and the lines
  # between fill the expected middle rows (discount, taxes) in order. An
  # expected row with no line reads as nil, and a line with no expected row is
  # kept under an :unexpected_<n> name, so the caller sees both. A totals block
  # it cannot place reads as nil or empty rather than as a guess.
  module PrintedTotalsReader
    EDGE_ROWS = %i[sub_total total].freeze

    module_function

    # text: the PDF text. expected_rows: { row name => "label value" }, in print order.
    def read(text, expected_rows)
      lines = text.to_s.lines.map(&:squish).reject(&:empty?)
      sub_total_at = indexes_starting_with(lines, I18n.t("pdfs.invoices.sub_total"))
      return {}.freeze unless sub_total_at.one?

      start = sub_total_at.first
      # Every total-due line in the document counts, above the sub-total too:
      # two of them leave the client with two totals, so neither is read as the total.
      total_label = I18n.t("pdfs.invoices.total_due")
      total_at = indexes_starting_with(lines, total_label)
      finish = total_at.find { |index| index > start } || lines.size
      middle_lines = lines[(start + 1)...finish]
      total = total_line(lines, total_at.first, total_label) if total_at.one? && total_at.first > start

      {
        sub_total: lines[start],
        **middle_rows(expected_rows.keys - EDGE_ROWS, middle_lines),
        total:
      }.freeze
    end

    # The template prints the grand total in a larger font than its label, so
    # their baselines differ and the PDF text can put the value on the line
    # below a bare label. That next line is read back as the label's value.
    def total_line(lines, index, label)
      line = lines[index]
      value = lines[index + 1]
      line == label && value ? "#{line} #{value}" : line
    end

    def middle_rows(expected_names, printed_lines)
      expected = expected_names.each_with_index.to_h { |name, index| [name, printed_lines[index]] }
      unexpected = printed_lines.drop(expected_names.size).each_with_index.to_h do |line, index|
        [:"unexpected_#{index}", line]
      end
      expected.merge(unexpected)
    end

    def indexes_starting_with(lines, label)
      lines.each_index.select { |index| lines[index] == label || lines[index].start_with?("#{label} ") }
    end

    private_class_method :total_line, :middle_rows, :indexes_starting_with
  end
end
