# frozen_string_literal: true

require "json"

module TimekeepingContract
  # In-memory idempotency receipts (contracts/timekeeping/idempotency.yml).
  # A receipt is stored only for an answer in the contract's stored_statuses
  # class (2xx), so a retry after an error, a 409 included, is evaluated again.
  # A successful answer that changed nothing is stored only for an operation
  # the contract lists in owned_target_stored_operations whose target belongs
  # to the requesting company; any other is evaluated again on retry.
  class IdempotencyReceipts
    # What an answer block returns, in place of the bare response, for a
    # successful answer that changed nothing. owned_target says whether the
    # command's target belongs to the requesting company.
    Unchanged = Data.define(:response, :owned_target) do
      def initialize(response:, owned_target: false)
        super
      end
    end

    # Which request facts a receipt is keyed by. The contract scopes it by
    # company, actor, operation and key, so no other caller can match it.
    SCOPED_RECEIPT_KEY = ->(company_scope:, actor:, operation:, key:) { [company_scope, actor, operation, key] }

    # Whether an answer is stored: stored_statuses names a status class such as "2xx".
    STORE_CONTRACT_STATUSES = ->(status:, stored_statuses:) { status.to_s.start_with?(stored_statuses.delete_suffix("xx")) }

    # Whether an answer that changed nothing is stored. An operation is its
    # route name followed by its target, such as "detach_entries 77", and the
    # contract lists route names.
    STORE_CONTRACT_UNCHANGED = lambda do |operation:, owned_target:, owned_target_stored_operations:|
      owned_target && owned_target_stored_operations.include?(operation.split.first)
    end

    def initialize(receipt_key: SCOPED_RECEIPT_KEY, reject_reused_key: true, store_answer: STORE_CONTRACT_STATUSES,
                   store_unchanged: STORE_CONTRACT_UNCHANGED)
      @contract = TimekeepingContract.load(:idempotency)
      @receipt_key = receipt_key
      @reject_reused_key = reject_reused_key
      @store_answer = store_answer
      @store_unchanged = store_unchanged
      @receipts = {}
    end

    # Returns the stored answer for a replay of the same request, the
    # key_reused error for the same key with a new request, and otherwise the
    # answer the block evaluates. The block returns a response, or an
    # Unchanged holding one when the answer changed nothing. A request without
    # a key is always evaluated.
    #
    # fingerprint is the value the request names in Idempotency-Fingerprint,
    # or nil. As Timekeeping::EntryCommand#matches_fingerprint? does, a
    # receipt stores the named fingerprint in place of the body, and a stored
    # receipt matches either the named fingerprint or the body, so a retry
    # whose body was built from changed state still replays.
    #
    # answer_fields are the source fields a replay-only update names in
    # TimekeepingRules::AnswerFields::HEADER. As
    # Timekeeping::EntryCommand#matches_answer? does, a stored receipt also
    # matches the body rebuilt with only those fields taken from the stored
    # answer, so an older receipt stored under the body still replays after
    # the entry's source fields changed.
    # :reek:LongParameterList
    def answer(company_scope:, actor:, operation:, key:, body:, fingerprint: nil, answer_fields: [])
      return response_of(yield) if key.nil?

      receipt_key = @receipt_key.call(company_scope:, actor:, operation:, key:)
      stored = @receipts[receipt_key]
      if stored
        if stored_for?(stored, body:, fingerprint:, answer_fields:)
          return Response.new(status: stored.fetch(:status), body: Wire.copy(stored.fetch(:body)))
        end
        return Wire.error(@contract, "key_reused") if @reject_reused_key
      end

      evaluated = yield
      response = response_of(evaluated)
      if stored?(operation, response, evaluated)
        store(company_scope:, actor:, operation:, key:, body:, response:, fingerprint:)
      end
      response
    end

    # Stores response as the receipt for the request, whatever its status,
    # under the named fingerprint when there is one and the body otherwise.
    def store(company_scope:, actor:, operation:, key:, body:, response:, fingerprint: nil)
      receipt_key = @receipt_key.call(company_scope:, actor:, operation:, key:)
      # A private copy, so a caller editing its answer cannot change what a replay returns.
      @receipts[receipt_key] = { company_scope:, fingerprint: fingerprint || JSON.generate(body),
                                 status: response.status, body: Wire.copy(response.body) }
    end

    # How many receipts are stored for the company, whatever the receipt key holds.
    def count(company_scope:)
      @receipts.values.count { |receipt| receipt.fetch(:company_scope) == company_scope }
    end

    private

      # Whether the stored receipt was stored for this request: under the
      # named fingerprint, the body, or the body rebuilt from the stored answer.
      def stored_for?(stored, body:, fingerprint:, answer_fields:)
        candidates = [fingerprint, JSON.generate(body)]
        unless answer_fields.empty?
          rebuilt = TimekeepingRules::AnswerFields.rebuilt_body(body, answer: stored.fetch(:body), fields: answer_fields)
          candidates << JSON.generate(rebuilt) unless rebuilt.nil?
        end
        candidates.include?(stored.fetch(:fingerprint))
      end

      def response_of(evaluated)
        evaluated.is_a?(Unchanged) ? evaluated.response : evaluated
      end

      def stored?(operation, response, evaluated)
        return false unless @store_answer.call(status: response.status, stored_statuses: @contract.fetch("stored_statuses"))
        return true unless evaluated.is_a?(Unchanged)

        @store_unchanged.call(operation:, owned_target: evaluated.owned_target,
                              owned_target_stored_operations: @contract.fetch("owned_target_stored_operations"))
      end
  end
end
