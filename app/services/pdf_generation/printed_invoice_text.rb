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
      lines = text.to_s.lines.map(&:squish).compact_blank

      {
        sub_total: value_after(lines, labels.fetch(:sub_total)),
        total: value_after(lines, labels.fetch(:total)),
        discount: value_after(lines, labels.fetch(:discount))&.delete_prefix("-"),
        taxes: labels.fetch(:taxes).map { |label| [label, value_after(lines, label)] }
      }
    end

    # The rest of the line that starts with the label. A label printed on no
    # line, with nothing after it, or on two lines with different values reads
    # as nil, because the value the client sees is then unknown.
    def value_after(lines, label)
      values = lines.filter_map do |line|
        next unless line.start_with?("#{label} ")

        line.delete_prefix(label).strip.presence
      end.uniq

      values.one? ? values.first : nil
    end
  end
end
