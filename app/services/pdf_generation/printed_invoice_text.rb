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
    # the text the template prints in front of that value. Labels are
    # squished like the PDF lines, because HTML prints any run of spaces in a
    # label, such as a tax named "City  Tax", as one space. The tax labels
    # come back squished.
    def read(text, labels:)
      sub_total, total, discount = labels.values_at(:sub_total, :total, :discount).map(&:squish)
      taxes = labels.fetch(:taxes).map(&:squish).uniq
      lines = text.to_s.lines.map(&:squish).compact_blank
      rows = totals_rows(labelled_rows(lines, [sub_total, total, discount, *taxes]), sub_total)

      {
        sub_total: single_value(rows, sub_total),
        total: single_value(rows, total),
        discount: single_value(rows, discount)&.delete_prefix("-"),
        taxes: taxes.flat_map { |label| tax_rows(rows, label) }
      }
    end

    # Each line as [label, value], under the longest known label it starts
    # with, so a tax named "VAT reduced" is never read as a "VAT" row. A line
    # that starts with no known label is nil.
    def labelled_rows(lines, labels)
      lines.map do |line|
        label = labels.select { |candidate| line.start_with?("#{candidate} ") }.max_by(&:length)
        label && [label, line.delete_prefix(label).strip.presence]
      end
    end

    # The template prints the totals after the line items, starting with the
    # sub-total row. Line item names and descriptions are typed by users and
    # can start with a total's label, so only the rows from the last
    # sub-total row on are read. Without a sub-total row no total is read.
    def totals_rows(rows, sub_total_label)
      start = rows.rindex { |row| row&.first == sub_total_label }
      start ? rows.drop(start).compact : []
    end

    # The value printed after the label. A label printed on no line, with
    # nothing after it, or on two lines with different values reads as nil,
    # because the value the client sees is then unknown.
    def single_value(rows, label)
      values = values_for(rows, label).uniq

      values.one? ? values.first : nil
    end

    # One row for every line printed under the tax label, so two taxes that
    # share a name each keep their own amount. A label printed on no line
    # gives one row with a nil value.
    def tax_rows(rows, label)
      values = values_for(rows, label)
      values = [nil] if values.empty?

      values.map { |value| [label, value] }
    end

    def values_for(rows, label)
      rows.filter_map { |row_label, value| value if row_label == label }
    end
  end
end
