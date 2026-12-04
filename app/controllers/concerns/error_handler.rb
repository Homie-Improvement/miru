# frozen_string_literal: true

module ErrorHandler
  extend ActiveSupport::Concern
  include OwnershipMovingResponse

  included do
    rescue_from ActionController::RoutingError, ActiveRecord::RecordNotFound, with: :handle_not_found_error
    rescue_from Pundit::NotAuthorizedError, with: :user_not_authorized
    rescue_from Discard::RecordNotDiscarded, with: :record_not_discarded
    rescue_from ActiveRecord::RecordInvalid, with: :record_invalid
    rescue_from Pagy::VariableError, with: :invalid_param_value
    rescue_from Timekeeping::EntryApiClient::Error, with: :timekeeping_unavailable
    rescue_from Timekeeping::BillingFence::OwnershipMoving, with: :render_ownership_moving
    rescue_from Timekeeping::Gateway::StaleGeneration, with: :render_stale_generation
    rescue_from Timekeeping::Gateway::EarlierSaveStored, with: :render_earlier_save_stored
    rescue_from Timekeeping::EntryWriteClient::Forbidden, with: :render_timekeeping_forbidden
    rescue_from Timekeeping::EntryWriteClient::Conflict, with: :render_entry_version_conflict
    rescue_from Timekeeping::EntryWriteClient::Rejected, with: :render_entry_write_rejected
    rescue_from Timekeeping::EntryWriteClient::KeyReused, with: :render_idempotency_key_reused
    rescue_from Timekeeping::EntryWriteClient::Locked, with: :render_entry_locked
    rescue_from Timekeeping::EntryWriteClient::DurationOutOfRange, with: :render_entry_duration_out_of_range
    rescue_from Timekeeping::EntryWriteClient::UnbilledNonBillableProject, with: :render_entry_unbilled_non_billable
    rescue_from Invoices::OperationErrors::Refused, with: :reservation_refused
    rescue_from Invoices::OperationErrors::PrepareRetryable,
                Invoices::OperationErrors::IntentNotPending,
                Invoices::OperationErrors::AdapterNotAvailable,
                with: :render_retryable_save
    rescue_from Invoices::OperationErrors::ReconciliationRequired, with: :render_reconciliation_required
    rescue_from Invoices::OperationErrors::SaveFailed, with: :render_save_failed
  end

  STALE_GENERATION_REASON = "stale_generation"
  RECONCILIATION_REQUIRED_REASON = "reconciliation_required"
  SAVE_FAILED_REASON = "save_failed"
  VERSION_CONFLICT_REASON = "version_conflict"

  # What a caller is told for each reason an invoice save was refused. The
  # text never names the invoice that holds the entry.
  RESERVATION_REFUSAL_MESSAGES = {
    "on_another_invoice" => "entry is on another invoice",
    "provisional_elsewhere" => "entry is being added to another invoice",
    "not_found" => "entry not found"
  }.freeze
  DEFAULT_RESERVATION_REFUSAL_MESSAGE = "entry cannot be added to this invoice"

  # The retryable prepare reasons a caller may be told. Any other reason is
  # internal (it can name operations or another company's records), so it is
  # reported as the generic PrepareRetryable reason instead.
  RENDERABLE_PREPARE_RETRY_REASONS = [
    Timekeeping::ReservationClient::CLAIM_LOCK_BUSY_REASON
  ].freeze

  private

    def reservation_refused(exception)
      reason = exception.outcome&.conflicts&.first&.fetch(:reason)
      message = RESERVATION_REFUSAL_MESSAGES.fetch(reason, DEFAULT_RESERVATION_REFUSAL_MESSAGE)

      respond_to do |format|
        format.json { render json: { errors: message }, status: 422 }
        format.html do
          flash.now[:alert] = message
          render file: "public/422.html", status: 422, layout: false
        end
      end
    end

    def handle_not_found_error(exception)
      message = exception.message || I18n.t("errors.not_found")

      respond_to do |format|
        format.json { render json: { errors: message }, status: 404 }
        format.html { render file: "public/404.html", status: 404, layout: false, alert: message }
      end
    end

    def user_not_authorized(exception)
      redirect_path = root_path
      policy = exception.policy
      policy_name = policy.class.to_s.underscore
      error_key = policy.try(:error_message_key) || exception.query

      message = I18n.t("#{policy_name}.#{error_key}", scope: "pundit", default: :default)
      message = I18n.t("pundit.different_workspace") if policy.try(:error_message_key) == :different_workspace

      respond_to do |format|
        format.html do
          flash.now[:alert] = message
          redirect_to redirect_path
        end
        format.json { render json: { errors: message }, status: 403 }
        format.any(:pdf, :csv) { render json: { errors: message }, status: 403 }
      end
    end

    def record_not_discarded(exception)
      message = exception.message

      respond_to do |format|
        format.json { render json: { errors: message }, status: 500 }
        format.html { render file: "public/500.html", status: 500, layout: false, alert: message }
      end
    end

    def record_invalid(exception)
      message = exception.message

      respond_to do |format|
        format.json { render json: { errors: exception.record.errors.full_messages.first }, status: 422 }
        format.html { render file: "public/422.html", status: 422, layout: false, alert: message }
      end
    end

    # The Timekeeping service owns entries and could not be read. The read
    # never falls back to the projection, so the client is told to retry.
    def timekeeping_unavailable(exception)
      message = exception.message

      respond_to do |format|
        format.json { render json: { errors: message }, status: 503 }
        format.html { render file: "public/500.html", status: 503, layout: false, alert: message }
      end
    end

    # The write expected an ownership generation that is no longer current, so
    # it changed nothing. The client reloads and retries against the new owner.
    def render_stale_generation(_exception)
      render json: { errors: I18n.t("errors.stale_generation"), reason: STALE_GENERATION_REASON }, status: 409
    end

    # The stored entry is the caller's own: the earlier create had the same
    # company, actor and body.
    def render_earlier_save_stored(exception)
      render json: { errors: I18n.t("errors.matches_earlier_save"),
                     reason: Timekeeping::Gateway::MATCHES_EARLIER_SAVE_REASON,
                     stored_entry_id: exception.entry_id }, status: 409
    end

    # The save failed in a way the same save can clear later: the reservation
    # could not be prepared (for example another save holds the entry's claim
    # lock), recovery already failed the save's intent, or no reservation
    # adapter is registered for the current entry owner. Only an allow-listed
    # reason is echoed; any other message becomes the generic reason. Rails
    # runs this handler only after the exception has left the invoice
    # transaction, so the save has already rolled back and its abort cleanup
    # has run.
    def render_retryable_save(exception)
      reason = exception.message
      reason = Invoices::OperationErrors::PrepareRetryable::DEFAULT_REASON unless
        RENDERABLE_PREPARE_RETRY_REASONS.include?(reason)

      response.headers["Retry-After"] = Timekeeping::BillingFence::RETRY_AFTER_SECONDS.to_s
      render json: { errors: I18n.t("errors.prepare_retryable"), reason: }, status: 503
    end

    # The entry store answered prepare with the state of an earlier save, so
    # nothing was changed. Repeating the same save does not clear this, so the
    # answer carries no Retry-After and asks the caller to reload instead.
    def render_reconciliation_required(_exception)
      render json: { errors: I18n.t("errors.reconciliation_required"), reason: RECONCILIATION_REQUIRED_REASON },
             status: 409
    end

    # The entry store answered prepare with an aborted operation whose intent
    # had already failed, so the save changed nothing. The answer carries no
    # Retry-After: the caller reloads the invoice and saves again.
    def render_save_failed(_exception)
      render json: { errors: I18n.t("errors.save_failed"), reason: SAVE_FAILED_REASON }, status: 409
    end

    # The answers below come from a forwarded Timekeeping entry write. Each
    # renders a fixed monolith message, never the exception's message or
    # Timekeeping's answer body.

    def render_timekeeping_forbidden(_exception)
      render json: { errors: I18n.t("pundit.default") }, status: 403
    end

    # The entry changed after it was checked, so nothing was written.
    def render_entry_version_conflict(_exception)
      render json: { errors: I18n.t("errors.entry_version_conflict"), reason: VERSION_CONFLICT_REASON }, status: 409
    end

    def render_entry_write_rejected(_exception)
      render json: { errors: I18n.t("errors.entry_write_rejected") }, status: 422
    end

    # The entry is locked and the user's primary role is employee: the same
    # 422 the legacy model validation answers.
    def render_entry_locked(_exception)
      render json: { errors: TimesheetEntry::LOCKED_EDIT_MESSAGE }, status: 422
    end

    # The owner refused a duration above the legacy bound: the same 422 text
    # the legacy model validation answers, built by ActiveModel from the
    # shared bound so the two cannot drift.
    def render_entry_duration_out_of_range(_exception)
      message = ActiveModel::Error.new(TimesheetEntry.new, :duration, :less_than_or_equal_to,
                                       count: TimekeepingRules::EntryRules::MAX_DURATION).full_message
      render json: { errors: message }, status: 422
    end

    # The owner refused an unbilled entry on a non-billable project: the same
    # 422 text the legacy model validation answers.
    def render_entry_unbilled_non_billable(_exception)
      render json: { errors: I18n.t("errors.validate_billable_project") }, status: 422
    end

    # The key was already used for a different request, so nothing was written.
    def render_idempotency_key_reused(_exception)
      render json: { errors: I18n.t("errors.entry_write_rejected"), reason: Timekeeping::Gateway::KEY_REUSED_REASON },
             status: 422
    end

    def invalid_param_value(exception)
      message = exception.message

      respond_to do |format|
        format.json { render json: { errors: message }, status: 400 }
        format.html { render file: "public/400.html", status: 400, layout: false, alert: message }
      end
    end
end
