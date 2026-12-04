# frozen_string_literal: true

require "digest"

module Timekeeping
  # Carries out one prepare, commit or abort of an invoice's reservations in a
  # single transaction, so the reservation change, the locked flips it causes
  # (entry version, audit and outbox rows), the operation row and the receipt
  # commit together or not at all. Any refusal or failure leaves nothing, so a
  # retry runs as a first attempt. The steps, in order:
  #
  # Before the transaction, a prepare is checked against the invoice's owner
  # (Timekeeping::InvoiceOwnership). An invoice that is not the path
  # company's answers not_found, exactly as an id no company uses does; one
  # whose owner the monolith cannot say answers reference_unavailable. Either
  # refusal stores nothing, so a retry is checked again. No HTTP call runs
  # while a lock is held.
  #
  # 1. Lock the operation key (company, service, operation_id), then the
  #    company's invoice, so commit and abort of one operation, and prepares
  #    for one invoice, wait in turn.
  # 2. Read the admission row (Timekeeping::Admission.locked_state) FOR SHARE,
  #    so stop_applying!, fence! and admit! wait for this transaction. While
  #    fenced, refuse as stale_generation anything but a commit or abort that
  #    carries the settling generation and names an operation this service
  #    stored at that generation. This comes before the stored answer, so a
  #    commit re-sent after stop_applying! is not replayed its old receipt.
  # 3. Re-read the stored answer: the operation row for prepare, the receipt
  #    for commit and abort. While admitted it comes before the generation
  #    check, so a retry of finished work replays even after the generation
  #    has moved. Then a body generation that is not the admitted generation
  #    (or, while settling, the settling generation) is stale_generation.
  # 4. Lock the entries involved FOR UPDATE in id order, then read their
  #    reservations and decide with TimekeepingRules::ReservationDecision.
  # 5. Change the reservations. Each entry whose locked flag flips gets
  #    version + 1, one audit row and, under the outbox lock, one snapshot.
  # 6. Store the operation state, and for commit and abort the receipt.
  #
  # An admit checks the entries a sent invoice gains and writes nothing.
  # Before the transaction it answers not_found only for an invoice another
  # company holds (InvoiceOwnership.not_held_by_another?), because a new
  # invoice's save admits its entries before the invoice row commits. It
  # skips steps 1 and 3 (it has no operation_id and nothing stored to
  # replay), is refused as stale_generation while fenced, and stops after
  # step 4.
  #
  # checkpoint is called with the name of each step as it finishes, so a spec
  # can hold a transaction at a known point or fail it after a given write.
  class ReservationOperations
    # The reservation wire carries no invoice status, so the provider applies
    # the desired set prepare stored as a draft's. Keeping a non-draft
    # invoice's entries is the job of the boundary that builds that set; a
    # retained disposition still releases nothing here.
    WIRE_INVOICE_STATUS = TimekeepingRules::ReservationDecision::DRAFT_STATUS
    ACTOR_TYPE = "service"
    INVOICE_LOCK = "invoice"
    PROVISIONAL = TimekeepingRules::ReservationDecision::PROVISIONAL
    COMMITTED = TimekeepingRules::ReservationDecision::COMMITTED
    RETAINED = "retained"

    # Operation states. COMMITTED names both a committed operation and a
    # committed reservation, as the contract does.
    PREPARED = "prepared"
    ABORTED = "aborted"

    # One request, its values already checked by the caller: company_id and
    # invoice_id are Integers, operation_id is a UUID string (nil for admit),
    # actor_name is the verified service name, disposition is "active" or
    # "retained" and entry_ids are Integers (both used by prepare and admit
    # only; admit's disposition is always "active"), and generation is the
    # body's value as sent. route is :prepare, :commit, :abort or :admit.
    Request = Data.define(:route, :company_id, :actor_name, :invoice_id, :operation_id, :generation, :disposition,
                          :entry_ids)

    ROUTES = { prepare: :prepare, commit: :commit, abort: :abort_operation, admit: :admit }.freeze
    # The routes that only check and store nothing. They carry no
    # operation_id, so they take no operation key and have no stored answer to
    # replay.
    UNKEYED_ROUTES = %i[admit].freeze
    # The only routes applied during a handoff's settle step: they finish
    # operations already registered, and never start new ones.
    SETTLING_ROUTES = %i[commit abort].freeze

    # What commit and abort answer for an operation that is already terminal:
    # the first of them won, so this one changes nothing.
    TERMINAL_ANSWERS = {
      commit: { "reserved" => 0, "released" => 0 }.freeze,
      abort: { "dropped" => 0 }.freeze
    }.freeze

    # The invoice check each route that names an invoice before any operation
    # for it is stored runs first, by the name of the check it calls. Commit
    # and abort act only on an operation the path company prepared.
    INVOICE_CHECKS = { prepare: :invoice_owned, admit: :invoice_not_held_by_another }.freeze

    # invoice_owned answers call(company_id:, invoice_id:) with whether the
    # invoice is the company's; invoice_not_held_by_another, with whether no
    # other company holds it. Both raise ReferenceClient::Unavailable when
    # that cannot be read.
    def initialize(checkpoint: ->(_step) { }, invoice_owned: InvoiceOwnership.method(:owned?),
                   invoice_not_held_by_another: InvoiceOwnership.method(:not_held_by_another?))
      @checkpoint = checkpoint
      @invoice_owned = invoice_owned
      @invoice_not_held_by_another = invoice_not_held_by_another
    end

    def call(request)
      return WriteOutcome.refusal(:not_found) unless invoice_allowed?(request)

      ApplicationRecord.transaction { run(request) }
    rescue ReferenceClient::Unavailable
      # Ownership is unknown, so the prepare is neither applied nor answered
      # as not_found; nothing has been written and the caller may retry.
      WriteOutcome.refusal(:reference_unavailable)
    rescue ActiveRecord::RecordNotUnique
      # A backstop: the operation and invoice locks normally stop two writers
      # from both reaching an insert. The failed transaction has rolled back
      # every row it wrote, so what is stored now decides the answer. While
      # fenced, the settle step decides first, as in run, so this path never
      # replays a receipt that run would refuse.
      stored = settling_refusal(request, Admission.locked_state) || stored_answer(request) ||
               (request.route == :prepare && unresolved_refusal(request))
      raise unless stored

      stored
    rescue WriteSteps::UnpublishableRows => error
      # A flipped entry's stored row the projection would refuse. The
      # transaction has rolled back the reservation change, the operation row,
      # the flips and the receipt, so a retry is checked again against what is
      # stored then.
      error.outcome
    end

    private

      attr_reader :checkpoint, :invoice_owned, :invoice_not_held_by_another

      def invoice_allowed?(request)
        check = INVOICE_CHECKS[request.route]
        check.nil? || send(check).call(company_id: request.company_id, invoice_id: request.invoice_id)
      end

      def run(request)
        keyed = !UNKEYED_ROUTES.include?(request.route)
        lock_operation(request) if keyed
        admission = Admission.locked_state
        refusal = settling_refusal(request, admission)
        return refusal if refusal

        stored = keyed && stored_answer(request)
        checkpoint.call(:operation_checked)
        return stored if stored

        # A fenced request that got here passed settling_refusal, so it runs
        # at the settling generation and its snapshots carry that generation.
        generation = admission.generation || admission.settling_generation
        checkpoint.call(:generation_checked)
        return WriteOutcome.refusal(:stale_generation) unless WriteSteps.generation_matches?(request.generation, generation)

        send(ROUTES.fetch(request.route), request, generation)
      end

      def lock_operation(request)
        WriteSteps.lock_key(request.company_id, ACTOR_TYPE, request.actor_name, request.operation_id)
        WriteSteps.lock_key(request.company_id, INVOICE_LOCK, request.invoice_id)
      end

      # nil while admitted, or for a fenced request the settle step still
      # applies; stale_generation for every other fenced request.
      def settling_refusal(request, admission)
        return unless admission.generation.nil?
        return if settling_applies?(request, admission.settling_generation)

        WriteOutcome.refusal(:stale_generation)
      end

      # A missing settling generation never matches, so outside a settle step
      # nothing applies while fenced.
      def settling_applies?(request, settling_generation)
        SETTLING_ROUTES.include?(request.route) &&
          WriteSteps.generation_matches?(request.generation, settling_generation) &&
          find_operation(request)&.generation == settling_generation
      end

      # Prepare answers from its operation row with the operation's current
      # state; commit and abort answer from their receipt. nil when neither
      # is stored yet.
      def stored_answer(request)
        if request.route == :prepare
          operation = find_operation(request)
          operation && prepare_replay(operation, request)
        else
          receipt = find_receipt(request)
          receipt && receipt_answer(receipt, request)
        end
      end

      def prepare(request, generation)
        unresolved = unresolved_refusal(request)
        return unresolved if unresolved

        entries, decision = locked_decision(request)
        return conflict_refusal(decision[:conflicts]) unless decision[:conflicts].empty?

        operation = InvoiceOperation.create!(
          company_id: request.company_id, invoice_id: request.invoice_id, operation_id: request.operation_id,
          actor_name: request.actor_name, state: PREPARED, desired_entry_ids: request.entry_ids,
          disposition: request.disposition, generation:, created_at: Time.current
        )
        reserve_provisionally(operation, decision[:reserve] + retained_by_this(operation, request.entry_ids))
        record_locked_flips(request, entries, generation)
        prepare_answer(operation)
      end

      # Prepare's entry locks and decision, without its writes, for the
      # entries a sent invoice gains: answers the conflicts, or each requested
      # entry under the path company. The row locks make it wait on a
      # concurrent prepare of the same entries.
      def admit(request, _generation)
        _entries, decision = locked_decision(request)
        return conflict_refusal(decision[:conflicts]) unless decision[:conflicts].empty?

        admitted = request.entry_ids.uniq.map { |entry_id| { "entry_id" => entry_id, "company_id" => request.company_id } }
        WriteOutcome.success(200, "entries" => admitted)
      end

      # Locks the request's entries in id order, then decides the request's
      # desired set against their reservations. Returns the locked entries and
      # the decision; discarded entries take no part, so they are not_found.
      def locked_decision(request)
        entries = lock_entries(request.company_id, request.entry_ids)
        checkpoint.call(:rows_locked)
        kept_ids = entries.filter_map { |entry| entry.id if entry.discarded_at.nil? }
        decision = TimekeepingRules::ReservationDecision.call(
          current: decision_reservations(request.company_id, kept_ids, request.invoice_id), desired: request.entry_ids,
          disposition: request.disposition, invoice_status: WIRE_INVOICE_STATUS
        )
        [entries, decision]
      end

      # The desired entries this invoice already holds only as a retained
      # owner. A successor's prepare may take such an entry, so this operation
      # claims each one with a provisional row as well: whichever operation
      # prepares first holds the entry, the other is refused as
      # provisional_elsewhere, and each commit then finds its whole desired
      # set reserved.
      def retained_by_this(operation, entry_ids)
        invoice_committed(operation).where(entry_id: entry_ids, disposition: RETAINED).pluck(:entry_id)
      end

      def commit(request, generation)
        operation = find_operation(request)
        return WriteOutcome.refusal(:not_found) unless operation&.invoice_id == request.invoice_id
        return finish(request, TERMINAL_ANSWERS.fetch(:commit)) unless operation.state == PREPARED

        entries = lock_entries(request.company_id, (own_provisional(operation) + invoice_committed(operation)).pluck(:entry_id))
        checkpoint.call(:rows_locked)
        claimed_ids = own_provisional(operation).pluck(:entry_id)
        held_ids = invoice_committed(operation).pluck(:entry_id)
        # A claimed entry this invoice already held is kept, not newly reserved.
        reserved_ids = claimed_ids - held_ids
        released_ids = TimekeepingRules::ReservationDecision.call(
          current: decision_reservations(request.company_id, held_ids, operation.invoice_id),
          desired: operation.desired_entry_ids, disposition: operation.disposition, invoice_status: WIRE_INVOICE_STATUS
        )[:release]

        make_desired_set_the_reservation_set(operation, claimed_ids, released_ids)
        record_locked_flips(request, entries, generation)
        operation.update!(state: COMMITTED, finished_at: Time.current)
        finish(request, "reserved" => reserved_ids.size, "released" => released_ids.size)
      end

      def abort_operation(request, generation)
        operation = find_operation(request)
        return WriteOutcome.refusal(:not_found) unless operation&.invoice_id == request.invoice_id
        return finish(request, TERMINAL_ANSWERS.fetch(:abort)) unless operation.state == PREPARED

        entries = lock_entries(request.company_id, own_provisional(operation).pluck(:entry_id))
        checkpoint.call(:rows_locked)
        # A claim on an entry this invoice still holds as its retained owner
        # gives nothing up, so it is not counted as dropped.
        kept = invoice_committed(operation).select(:entry_id)
        dropped = own_provisional(operation).where.not(entry_id: kept).delete_all
        own_provisional(operation).delete_all
        record_locked_flips(request, entries, generation)
        operation.update!(state: ABORTED, finished_at: Time.current)
        finish(request, "dropped" => dropped)
      end

      # Commit order matters for the one-committed-per-entry index: a retained
      # committed row on an entry this operation claimed gives way first (a
      # predecessor's, or this invoice's own when it claimed it back), then
      # the released rows go, then this operation's provisional rows become
      # committed, and every row the invoice holds takes the operation's
      # disposition. An active committed row is never removed: prepare refuses
      # such an entry to every other invoice.
      def make_desired_set_the_reservation_set(operation, claimed_ids, released_ids)
        Reservation.where(company_id: operation.company_id, entry_id: claimed_ids, state: COMMITTED,
                          disposition: RETAINED).delete_all
        invoice_committed(operation).where(entry_id: released_ids).delete_all
        own_provisional(operation).update_all(state: COMMITTED)
        invoice_committed(operation).update_all(disposition: operation.disposition)
      end

      def reserve_provisionally(operation, entry_ids)
        return if entry_ids.empty?

        now = Time.current
        Reservation.insert_all!(entry_ids.map do |entry_id|
          { company_id: operation.company_id, entry_id:, invoice_id: operation.invoice_id, state: PROVISIONAL,
            disposition: operation.disposition, operation_id: operation.operation_id,
            invoice_operation_id: operation.id, created_at: now }
        end)
      end

      # Rows are selected by the owning operation's id, never by operation_id
      # alone, so another service's operation with the same id is not touched.
      def own_provisional(operation)
        Reservation.where(company_id: operation.company_id, invoice_operation_id: operation.id, state: PROVISIONAL)
      end

      def invoice_committed(operation)
        Reservation.where(company_id: operation.company_id, invoice_id: operation.invoice_id, state: COMMITTED)
      end

      # The company's entries with these ids, discarded ones included, locked
      # in id order so two writers over the same entries wait in turn. The
      # reservation flag is read in a second statement once the locks are
      # held: a statement that waited on a lock still evaluates its
      # reservation subquery against the snapshot taken before the wait, so it
      # would miss the change the lock holder just committed.
      def lock_entries(company_id, entry_ids)
        ids = Entry.where(company_id:, id: entry_ids.uniq).order(:id).lock("FOR UPDATE").pluck(:id)
        WriteSteps.reserved_rows(company_id, ids).values_at(*ids)
      end

      # Each entry's reservations in the form ReservationDecision reads, seen
      # from invoice_id. An id left out is one outside the company.
      def decision_reservations(company_id, entry_ids, invoice_id)
        found = Reservation.where(company_id:, entry_id: entry_ids).group_by(&:entry_id)
        entry_ids.index_with do |entry_id|
          found.fetch(entry_id, []).map do |reservation|
            { invoice: reservation.invoice_id == invoice_id ? :this : :other, state: reservation.state,
              disposition: reservation.disposition }
          end
        end
      end

      # locked mirrors whether the entry has any reservation, so each locked
      # entry whose flag changed is an entry change: its version rises, and it
      # gets one audit row and one outbox snapshot. A change that keeps the
      # flag, such as provisional to committed, writes none of them.
      def record_locked_flips(request, entries, generation)
        after = WriteSteps.reserved_rows(request.company_id, entries.map(&:id))
        flipped = entries.reject { |entry| after.fetch(entry.id).reserved == entry.reserved }
        checkpoint.call(:reservations_written)
        return if flipped.empty?

        flipped_ids = flipped.map(&:id)
        Entry.where(company_id: request.company_id, id: flipped_ids)
          .update_all(["version = version + 1, updated_at = ?", Time.current])
        rows = WriteSteps.reserved_rows(request.company_id, flipped_ids)
        checkpoint.call(:entry_written)
        WriteSteps.write_audit(company_id: request.company_id, actor: actor(request), action: request.route.to_s,
                               events: flipped.map { |entry| locked_event(entry) })
        checkpoint.call(:audit_written)
        WriteSteps.write_outbox(flipped_ids.map { |id| rows.fetch(id) }, generation)
        checkpoint.call(:outbox_written)
      end

      def locked_event(entry)
        { entry_id: entry.id, before: { "locked" => entry.reserved }, after: { "locked" => !entry.reserved },
          entry_created_at: entry.created_at }
      end

      def actor(request)
        { actor_type: ACTOR_TYPE, actor_name: request.actor_name }
      end

      def find_operation(request)
        InvoiceOperation.find_by(company_id: request.company_id, actor_name: request.actor_name,
                                 operation_id: request.operation_id)
      end

      # A prepare replayed with another invoice, disposition or entry set is
      # a reused key, not a replay.
      def prepare_replay(operation, request)
        same = [operation.invoice_id, operation.disposition, operation.desired_entry_ids] ==
               [request.invoice_id, request.disposition, request.entry_ids]
        same ? prepare_answer(operation) : WriteOutcome.refusal(:idempotency_key_reused)
      end

      def prepare_answer(operation)
        entries = operation.desired_entry_ids.map { |entry_id| { "entry_id" => entry_id, "company_id" => operation.company_id } }
        WriteOutcome.success(200, "operation_id" => operation.operation_id, "state" => operation.state, "entries" => entries)
      end

      # Another operation still prepared for this invoice must be committed or
      # aborted first; the caller retries it by the id this names.
      def unresolved_refusal(request)
        open = InvoiceOperation.find_by(company_id: request.company_id, invoice_id: request.invoice_id, state: PREPARED)
        return unless open

        WriteOutcome.success(Reasons.status(:unresolved_operation),
                             "reason" => "unresolved_operation", "operation_id" => open.operation_id, "retryable" => true)
      end

      def conflict_refusal(conflicts)
        body = conflicts.map { |conflict| { "entry_id" => conflict[:entry_id], "reason" => conflict[:reason].to_s } }
        WriteOutcome.success(Reasons.status(:conflict), "reason" => "conflict", "conflicts" => body)
      end

      def finish(request, payload)
        outcome = WriteOutcome.success(200, payload)
        ServiceIdempotencyReceipt.create!(
          company_id: request.company_id, actor_name: request.actor_name, operation: request.route.to_s,
          key: request.operation_id, fingerprint: fingerprint(request), status: outcome.status, body: outcome.body,
          created_at: Time.current
        )
        checkpoint.call(:receipt_written)
        outcome
      end

      def find_receipt(request)
        ServiceIdempotencyReceipt.find_by(company_id: request.company_id, actor_name: request.actor_name,
                                          operation: request.route.to_s, key: request.operation_id)
      end

      def receipt_answer(receipt, request)
        return WriteOutcome.refusal(:idempotency_key_reused) unless receipt.fingerprint == fingerprint(request)

        WriteOutcome.new(status: receipt.status, body: receipt.body)
      end

      # Commit and abort act only on what prepare stored, so the invoice is
      # all a replay must repeat; entries or a generation sent with the body
      # play no part.
      def fingerprint(request)
        Digest::SHA256.hexdigest(JSON.generate("invoice_id" => request.invoice_id))
      end
  end
end
