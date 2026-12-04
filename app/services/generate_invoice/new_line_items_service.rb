# frozen_string_literal: true

module GenerateInvoice
  # The entries a user may put on a new invoice for one client. Choosing them
  # decides money, so they are read from the store that owns entries now
  # (docs/architecture/timekeeping-soa.md section 3.3), never from the
  # timesheet_entries projection once it lags behind: an entry logged while
  # snapshot delivery is paused can be invoiced at once.
  class NewLineItemsService < ApplicationService
    # How one where-hash value matches an entry's attribute, read in memory as
    # ActiveRecord would read it in SQL. Each builds, once per request, a test
    # on the attribute's value. cast turns a value into the attribute's type,
    # so "5" matches user 5 and a time range covers dates. A list becomes a
    # Set, because the list of entries already invoiced grows with history.
    VALUE_MATCHERS = {
      Array => ->(expected, cast) {
        allowed = expected.to_set { |value| cast.call(value) }
        ->(actual) { allowed.include?(actual) }
      },
      Range => ->(expected, cast) {
        range = Range.new(cast.call(expected.begin), cast.call(expected.end), expected.exclude_end?)
        ->(actual) { range.cover?(actual) }
      },
      NilClass => ->(_expected, _cast) { ->(actual) { actual.nil? } }
    }.freeze
    SCALAR_MATCHER = ->(expected, cast) {
      value = cast.call(expected)
      ->(actual) { actual == value }
    }

    attr_reader :client, :projects, :params, :acting_user
    attr_accessor :total_count

    def initialize(client, params, acting_user:)
      @client = client
      @params = params
      @acting_user = acting_user
      @projects = client.projects.includes(:project_members).kept
    end

    def process
      {
        filter_options: {
          team_members: team_members_of_projects
        },
        new_line_item_entries:,
        total_new_line_items: total_count
      }
    end

    private

      # The kept entries of the client's projects in its company, from the
      # owner, narrowed by the where-clause's plain column conditions where the
      # store can apply them. Read once per request and never cached beyond it.
      def owned_entries
        @owned_entries ||= Timekeeping::EntryReader.list_for_projects(
          company_id: client.company_id, project_ids: projects.ids, acting_user_id: acting_user.id,
          narrow_to: where_clause.reject { |_attribute, expected| expected.is_a?(Hash) }
        )
      end

      # Sending team members list for filter dropdown options
      def team_members_of_projects
        @team_members_of_projects ||= User.where(id: owned_entries.user_ids)
      end

      # The entries already on one of this company's kept invoices, directly or
      # through a project line's links, plus the ones the user has selected.
      # It reads invoice rows only: an entry the owner holds but the projection
      # does not yet must still count as taken, or it would be offered twice.
      def filtered_ids
        @filtered_ids ||= begin
          company_kept_invoice_ids = Invoice.kept.where(company_id: client.company_id).select(:id)
          direct_entry_ids = InvoiceLineItem.where(invoice_id: company_kept_invoice_ids)
            .where.not(timesheet_entry_id: nil)
            .pluck(:timesheet_entry_id)
          linked_entry_ids = InvoiceLineItemTimeEntry.joins(:invoice_line_item)
            .where(invoice_line_items: { invoice_id: company_kept_invoice_ids })
            .pluck(:timesheet_entry_id)

          params[:selected_entries].to_a | direct_entry_ids | linked_entry_ids
        end
      end

      def where_clause
        @where_clause ||= begin
          allowed_project_ids = @projects.ids
          filters = TimeEntries::Filters.process(params)
          filters[:project_id] = Array(filters[:project_id]) & allowed_project_ids if filters[:project_id]

          {
            project_id: allowed_project_ids,
            company_id: client.company_id,
            id: { not: filtered_ids },
            bill_status: "unbilled",
            discarded_at: nil
          }.merge(filters)
        end
      end

      def search_term
        @_search_term = params[:search_term].presence || "*"
      end

      def new_line_item_entries
        timesheet_entries = search_timesheet_entries(search_term, where_clause)

        @total_count = timesheet_entries.size
        format_timesheet_entries(timesheet_entries)
      end

      def search_timesheet_entries(search_term, where_clause)
        tests = entry_tests(where_clause)
        entries = owned_entries.entries.select { |entry| tests.all? { |test| test.call(entry) } }
        return entries if search_term.blank? || search_term == "*"

        # Kept in the search's rank order, best match first, as the scope returns it.
        entries_by_id = entries.index_by(&:id)
        note_search_ids(entries, search_term).filter_map { |id| entries_by_id[id] }
      end

      # One test per condition, built before any entry is read. Every store is
      # tested, including the ones already narrowed in their query, because
      # Timekeeping's answer is not narrowed and all stores must match alike.
      def entry_tests(conditions)
        conditions.map do |attribute, expected|
          negated = expected.is_a?(Hash) && expected.key?(:not)
          value_test = value_test(attribute, negated ? expected[:not] : expected)
          ->(entry) do
            matches = value_test.call(entry.public_send(attribute))
            negated ? !matches : matches
          end
        end
      end

      def value_test(attribute, expected)
        type = TimesheetEntry.type_for_attribute(attribute.to_s)
        matcher = VALUE_MATCHERS.find { |klass, _matcher| expected.is_a?(klass) }&.last || SCALAR_MATCHER
        matcher.call(expected, ->(value) { type.cast(value) })
      end

      # Runs the existing TimesheetEntry.pg_search scope, so the note search
      # keeps its English stemming and prefix matching for every store. The
      # owner's entries may have no timesheet_entries row yet, so the scope
      # reads a common table expression of the candidates' ids and notes that
      # takes the table's name, and never the table itself.
      def note_search_ids(entries, term)
        return [] if entries.empty?

        rows = entries.map do |entry|
          ApplicationRecord.sanitize_sql_array(["(?::bigint, ?::text)", entry.id, entry.note.to_s])
        end
        candidates = Arel.sql("SELECT * FROM (VALUES #{rows.join(', ')}) AS candidates (id, note)")
        TimesheetEntry.unscoped.with(timesheet_entries: candidates).pg_search(term).pluck(:id)
      end

      def format_timesheet_entries(timesheet_entries)
        user_project_rates = ProjectMembersPresenter.new(projects).project_to_member_hourly_rate

        return format_project_aggregates(timesheet_entries, user_project_rates) if group_by_project?

        timesheet_entries.map do |timesheet_entry|
          rate = user_project_rates[timesheet_entry.project_id][timesheet_entry.user_id]

          {
            selection_id: "timesheet-entry-#{timesheet_entry.id}",
            timesheet_entry_id: timesheet_entry.id,
            linked_timesheet_entry_ids: [],
            user_id: timesheet_entry.user_id,
            project_id: timesheet_entry.project_id,
            project_name: timesheet_entry.project.name,
            first_name: timesheet_entry.user.first_name,
            last_name: timesheet_entry.user.last_name,
            description: timesheet_entry.note,
            date: timesheet_entry.work_date,
            quantity: timesheet_entry.duration,
            rate:
          }
        end
      end

      def group_by_project?
        ActiveModel::Type::Boolean.new.cast(params[:group_by_project])
      end

      def format_project_aggregates(timesheet_entries, user_project_rates)
        timesheet_entries
          .group_by { |entry| [entry.project_id, entry.user_id, user_project_rates[entry.project_id][entry.user_id]] }
          .map do |(project_id, user_id, rate), entries|
            first_entry = entries.first
            work_dates = entries.map(&:work_date)

            {
              selection_id: "project-aggregate-#{project_id}-#{user_id}-#{formatted_rate(rate)}",
              timesheet_entry_id: nil,
              linked_timesheet_entry_ids: entries.map(&:id),
              user_id:,
              project_id:,
              project_name: first_entry.project.name,
              first_name: nil,
              last_name: nil,
              name: first_entry.project.name,
              description: "#{first_entry.user.full_name} - #{entries.size} entries",
              date: work_dates.min,
              date_range: [work_dates.min, work_dates.max].uniq.join(" - "),
              quantity: entries.sum(&:duration),
              rate:,
              entry_count: entries.size
            }
          end
      end

      def formatted_rate(rate)
        return rate.to_s("F") if rate.is_a?(BigDecimal)

        rate.to_s
      end
  end
end
