# frozen_string_literal: true

module Invoices
  # Finds the entries of a reservation request that another kept invoice of
  # the same company already claims, through an active holding or through its
  # direct or grouped lines (Invoices::EntryClaims#other_active_claim). An
  # entry the requesting invoice's own active holding lists is not refused.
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
    TRY_LOCK_SQL = "SELECT pg_try_advisory_xact_lock(hashtextextended(?, 0))"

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

    # Like lock_entries, but never waits: returns false as soon as another
    # transaction holds one of the locks. Locks taken before that one stay
    # held until the caller's outermost transaction ends.
    def self.try_lock_entries(company_id, entry_ids)
      raise ArgumentError, "company_id is required" if company_id.nil?

      connection = ApplicationRecord.connection
      entry_ids.uniq.sort.all? do |entry_id|
        connection.select_value(ApplicationRecord.sanitize_sql_array([TRY_LOCK_SQL, lock_key(company_id, entry_id)]))
      end
    end

    def self.lock_key(company_id, entry_id)
      "invoice_entry_claim:#{company_id}:#{entry_id}"
    end

    # Returns { entry_id:, reason: } for each requested entry another kept
    # invoice claims, in the request's entry order; [] when there is none.
    # The service owns the company decision, so the entry is treated as in
    # the company here, and the reason comes from the shared decision table.
    #
    # The check never waits for a lock another transaction holds: it returns
    # nil instead of reading claims. Waiting here deadlocks a save that checks
    # several invoices' entries in one transaction.
    #
    # It takes no keywords. A caller that still passes the removed wait:
    # keyword gets an error naming that keyword, not a bare argument count.
    def conflicts(request, **unknown_keywords)
      raise ArgumentError, "unknown keyword: #{unknown_keywords.keys.map(&:inspect).join(', ')}" if unknown_keywords.any?
      return [] if request.entries.empty?

      ApplicationRecord.transaction do
        next unless self.class.try_lock_entries(request.company_id, request.entries)

        claims = EntryClaims.new(request.company_id, request.entries)
        request.entries.filter_map { |entry_id| conflict_for(request, claims, entry_id) }
      end
    end

    private

      def conflict_for(request, claims, entry_id)
        result = Timekeeping::ReservationRules.prepare_outcome({
          in_company: true, committed: ranked_claim(claims, entry_id, request.invoice_id),
          provisional: false, invoice_id: request.invoice_id
        })
        { entry_id:, reason: result.to_s } if Timekeeping::ReservationRules.refusal?(result)
      end

      # The claim the rules see, ranked as the other owners rank it: the
      # invoice's own active holding first, so a draft keeps an entry it
      # already holds, as the legacy owner keeps it. A holding that only
      # retains the entry yields to another kept invoice's active claim,
      # because retained means the entry may be taken.
      def ranked_claim(claims, entry_id, invoice_id)
        claim = claims.committed_claim(entry_id, invoice_id)
        return claim unless claim && claim[:disposition] == EntryClaims::RETAINED

        claims.other_active_claim(entry_id, invoice_id) || claim
      end
  end
end
