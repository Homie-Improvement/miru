# frozen_string_literal: true

module PdfGeneration
  # Reads the totals an invoice PDF prints from the PDF's extracted text.
  #
  # The text has no row markup, so each total is found by the label printed in
  # front of it, never by its position: a reordered or added row cannot pair a
  # label with another row's value. A total that cannot be read for certain is
  # nil, so the caller reports it instead of treating it as printed.
  module PrintedInvoiceText
    module_function

    # labels: { sub_total:, total:, discount:, taxes: [tax label, ...] }, each
    # the text the template prints in front of that value.
    def read(text, labels:)
      lines = totals_lines(text.to_s.lines.map(&:squish).compact_blank, labels.fetch(:sub_total))

      {
        sub_total: value_after(lines, labels.fetch(:sub_total)),
        total: value_after(lines, labels.fetch(:total)),
        discount: value_after(lines, labels.fetch(:discount))&.delete_prefix("-"),
        taxes: labels.fetch(:taxes).uniq.flat_map { |label| tax_rows(lines, label) }
      }
    end

    # The template prints the totals after the line items, starting with the
    # sub-total row. Line item names and descriptions are typed by users and
    # can start with a total's label, so only the lines from the last
    # sub-total row on are read. Without a sub-total row no total is read.
    def totals_lines(lines, sub_total_label)
      start = lines.rindex { |line| labelled?(line, sub_total_label) }
      start ? lines.drop(start) : []
    end

    # The rest of the line that starts with the label. A label printed on no
    # line, with nothing after it, or on two lines with different values reads
    # as nil, because the value the client sees is then unknown.
    def value_after(lines, label)
      values = values_after(lines, label).uniq

      values.one? ? values.first : nil
    end

    # One row for every line printed under the tax label, so two taxes that
    # share a name each keep their own amount. A label printed on no line
    # gives one row with a nil value.
    def tax_rows(lines, label)
      values = values_after(lines, label)
      values = [nil] if values.empty?

      values.map { |value| [label, value] }
    end

    def values_after(lines, label)
      lines.filter_map do |line|
        next unless labelled?(line, label)

        line.delete_prefix(label).strip.presence
      end
    end

    def labelled?(line, label)
      line.start_with?("#{label} ")
    end
  end
end
