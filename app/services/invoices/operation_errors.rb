# frozen_string_literal: true

module Invoices
  # Errors raised by the invoice operation coordinator, its delivery and its
  # adapter selection. Every one raised inside an invoice transaction unwinds
  # it, so the invoice change never commits after a failed reservation.
  module OperationErrors
    # The caller may try the same save again later and expect it to work.
    class Retryable < StandardError; end

    # The guarded update to `committed` changed no row: recovery already
    # failed the intent, so the invoice change must roll back.
    class IntentNotPending < Retryable
      def initialize(message = "intent_not_pending")
        super
      end
    end

    # No reservation adapter is registered for the current entry owner yet.
    class AdapterNotAvailable < Retryable
      def initialize(message = "adapter_not_available")
        super
      end
    end

    # The adapter answered `retryable` to prepare.
    class PrepareRetryable < Retryable
      DEFAULT_REASON = "prepare_retryable"

      def initialize(message = DEFAULT_REASON)
        super
      end
    end

    # The adapter answered prepare with a terminal state (`committed` or
    # `aborted`) that does not match the save's intent, for example an intent
    # still `pending`; the save never re-runs the change on such an answer.
    # It is not Retryable, although the reconciliation table marks this
    # fallback retryable: every save sends a new operation id, so repeating
    # the same save does not clear the mismatch. The caller is told to reload
    # the invoice and check it instead.
    class ReconciliationRequired < StandardError
      def initialize(message = "reconciliation_required")
        super
      end
    end

    # The adapter answered prepare with `aborted` and the save's intent is
    # `failed`: the operation already ended in failure, so the save fails
    # without a second change. It is not Retryable, because the
    # reconciliation table in contracts/timekeeping/reservations.yml marks
    # this outcome as not retryable.
    class SaveFailed < StandardError
      def initialize(message = "save_failed")
        super
      end
    end

    # The adapter refused the reservation. Carries the outcome so the caller
    # can read its conflicts.
    class Refused < StandardError
      attr_reader :outcome

      def initialize(outcome = nil, message = "reservation_refused")
        @outcome = outcome
        super(message)
      end
    end

    # The coordinator was called with no open transaction: a programming
    # error, never a refusal to show a caller.
    class NoTransaction < StandardError
      def initialize(message = "invoice_transaction_required")
        super
      end
    end
  end
end
