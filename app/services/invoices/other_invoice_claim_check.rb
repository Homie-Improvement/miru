# frozen_string_literal: true

module Invoices
  # Finds the entries of a reservation request that another kept invoice of
  # the same company already claims, through an active holding or through its
  # direct or grouped lines (Invoices::EntryClaims#other_active_claim).
  #
  # Under the Timekeeping owner a live sent invoice sends no reservation, so
  # the service cannot see the claims its lines make. This check reads them
  # from the monolith, which stores them.
  #
  # The check and the sent-invoice admit take the same per-entry lock first.
  # That way, whichever save locks an entry first commits its claim before
  # the other one reads claims. The lock is an advisory lock rather than a
  # row lock, because the entry may not be in the timesheet_entries
  # projection yet, and a row lock cannot lock a row that does not exist.
  class OtherInvoiceClaimCheck
    LOCK_SQL = "SELECT pg_advisory_xact_lock(hashtextextended(?, 0))"

    # Takes a transaction-scoped lock on each entry, in ascending id order so
    # two savers of overlapping entries cannot deadlock. The locks are held
    # until the caller's outermost transaction ends.
    def self.lock_entries(company_id, entry_ids)
      raise ArgumentError, "company_id is required" if company_id.nil?

      connection = ApplicationRecord.connection
      entry_ids.uniq.sort.each do |entry_id|
        connection.execute(ApplicationRecord.sanitize_sql_array([LOCK_SQL, lock_key(company_id, entry_id)]))
      end
      nil
    end

    def self.lock_key(company_id, entry_id)
      "invoice_entry_claim:#{company_id}:#{entry_id}"
    end

    # Returns { entry_id:, reason: } for each requested entry another kept
    # invoice claims, in the request's entry order; [] when there is none.
    # The service owns the company decision, so the entry is treated as in
    # the company here, and the reason comes from the shared decision table.
    def conflicts(request)
      return [] if request.entries.empty?

      ApplicationRecord.transaction do
        self.class.lock_entries(request.company_id, request.entries)
        claims = EntryClaims.new(request.company_id, request.entries)
        request.entries.filter_map { |entry_id| conflict_for(request, claims, entry_id) }
      end
    end

    private

      def conflict_for(request, claims, entry_id)
        claim = claims.other_active_claim(entry_id, request.invoice_id)
        return unless claim

        result = Timekeeping::ReservationRules.prepare_outcome({
          in_company: true, committed: claim, provisional: false, invoice_id: request.invoice_id
        })
        { entry_id:, reason: result.to_s } if Timekeeping::ReservationRules.refusal?(result)
      end
  end
end
