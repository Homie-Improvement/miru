# frozen_string_literal: true

module PdfGeneration
  # Reads the totals block of an invoice PDF's text: the lines from the
  # sub-total line to the total-due line, each kept whole as "label value"
  # with runs of whitespace collapsed.
  #
  # Rows are named after the expected rows (InvoiceTotals#printed_rows): the
  # first line is :sub_total, the total-due line is :total, and the lines
  # between fill the expected middle rows (discount, taxes) in order. A label
  # too long for the totals box wraps onto more lines; those lines are joined
  # into one row while they continue that row's expected label (see
  # wrapped_row). An expected row with no line reads as nil, and a line with no
  # expected row is kept under an :unexpected_<n> name, so the caller sees
  # both. A totals block it cannot place reads as nil or empty rather than as a
  # guess.
  module PrintedTotalsReader
    EDGE_ROWS = %i[sub_total total].freeze
    HYPHEN = "-"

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
        **middle_rows(expected_rows.except(*EDGE_ROWS), middle_lines),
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

    # Fills each expected middle row, in print order, from the next printed
    # line or lines. Lines left over are kept as unexpected rows.
    def middle_rows(expected_middle_rows, printed_lines)
      rows, leftover = expected_middle_rows.reduce([{}, printed_lines]) do |(read_rows, lines), (name, expected)|
        row, used = logical_row(lines, expected)
        [read_rows.merge(name => row), lines.drop(used)]
      end
      unexpected = leftover.each_with_index.to_h { |line, index| [:"unexpected_#{index}", line] }
      rows.merge(unexpected)
    end

    # Returns [printed row, number of lines it used]. A line that already
    # equals the expected row is never extended, so a whole row is never
    # joined into the row before it.
    def logical_row(lines, expected)
      first, *after = lines
      return [first, first ? 1 : 0] if first.nil? || first == expected

      wrapped_row(first, after, expected) || [first, 1]
    end

    # The totals box is narrow, so a long tax name wraps. Its value may share
    # the label's first line or its last line, depending on where the PDF text
    # places the value's baseline. Lines are joined only while their text
    # continues the expected label, and the row keeps the printed value, so a
    # wrong amount still differs from the expected row and a stray line stays
    # unexpected.
    def wrapped_row(first, after, expected)
      value_on_last_line_row(first, after, expected) || value_on_first_line_row(first, after, expected)
    end

    # "New York State and Local" / "Sales and Use Tax $8.75"
    def value_on_last_line_row(first, after, expected)
      return unless label_prefix?(first, expected)

      label, count = absorb_label_lines(first, after, expected)
      last = after[count]
      return unless last && continues_label?(label, last, expected)

      [join_pieces(label, last, expected), count + 2]
    end

    # "New York State and Local $8.75" / "Sales and Use Tax"
    def value_on_first_line_row(first, after, expected)
      words = first.split(" ")
      (1...words.size).reverse_each.lazy.filter_map do |label_words|
        head = words.first(label_words).join(" ")
        next unless label_prefix?(head, expected)

        label, count = absorb_label_lines(head, after, expected)
        ["#{label} #{words.drop(label_words).join(' ')}", count + 1] if count.positive?
      end.first
    end

    # Joins following lines onto label while the result is still a strict
    # prefix of the expected row. Returns [joined label, lines joined].
    def absorb_label_lines(label, lines, expected)
      lines.reduce([label, 0]) do |(joined, count), line|
        longer = join_pieces(joined, line, expected)
        break [joined, count] unless label_prefix?(longer, expected)

        [longer, count + 1]
      end
    end

    # A line that ends its label's last piece: its first word carries the
    # label on, and the rest is the printed value, right or wrong.
    def continues_label?(label, line, expected)
      candidate = join_pieces(label, line.split(" ").first, expected)
      candidate == expected || label_prefix?(candidate, expected)
    end

    # Pieces of a wrapped label are joined with a space, except after a line
    # that breaks after a hyphen inside a word ("State-" / "and-Local"), where
    # the expected text shows no space.
    def join_pieces(left, right, expected)
      hyphenated = "#{left}#{right}"
      return hyphenated if left.end_with?(HYPHEN) && expected.start_with?(hyphenated)

      "#{left} #{right}"
    end

    # True when text is a shorter start of expected that ends where a line can
    # break: before a space, or after a hyphen.
    def label_prefix?(text, expected)
      text.size < expected.size && expected.start_with?(text) &&
        (expected[text.size] == " " || text.end_with?(HYPHEN))
    end

    def indexes_starting_with(lines, label)
      lines.each_index.select { |index| lines[index] == label || lines[index].start_with?("#{label} ") }
    end

    private_class_method :total_line, :middle_rows, :logical_row, :wrapped_row, :value_on_last_line_row,
                         :value_on_first_line_row, :absorb_label_lines, :continues_label?, :join_pieces,
                         :label_prefix?, :indexes_starting_with
  end
end
