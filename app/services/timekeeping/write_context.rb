# frozen_string_literal: true

require "digest"

module Timekeeping
  # Who is writing entries, for which company, under which request. The
  # gateway reads identity only from here, never from Current, so a write
  # started outside a web request (a job, the CLI, an agent) names its actor
  # explicitly and cannot pick up whoever Current happens to hold.
  #
  # actor is the user the write acts for, and the user a forwarded write's
  # token is minted for. agent is set only when an agent acts for that user.
  # An agent_destroy write detaches a deleted agent's entries; its actor is
  # the agent's backing user, and a forwarded detach uses a service token.
  #
  # idempotency_key and if_match are the request's own Idempotency-Key and
  # If-Match headers, nil when the request sent none, so a client's retry
  # and its expected version reach the store that owns the entries.
  #
  # pending_create_slot is set only for a POST that sent no Idempotency-Key.
  # It names that create by its company, actor, agent, path and body, so a
  # re-send under a new request id after a failed answer finds the key its
  # failed try forwarded (Timekeeping::PendingCreateKeys).
  class WriteContext < Data.define(:company, :actor, :actor_kind, :request_id, :agent, :idempotency_key, :if_match,
                                   :pending_create_slot)
    ACTOR_KINDS = %w[user cli agent service import agent_destroy].freeze

    IDEMPOTENCY_KEY_HEADER = "Idempotency-Key"
    IF_MATCH_HEADER = "If-Match"
    SLOT_SEPARATOR = "\u001F"

    # The context of a write made for a web request: its request id and the
    # two headers, read here so every controller reads them alike. A blank
    # header counts as absent.
    def self.for_request(request, company:, actor:, actor_kind:, agent: nil)
      idempotency_key = request.headers[IDEMPOTENCY_KEY_HEADER].presence
      if idempotency_key.nil? && request.post?
        slot = pending_create_slot(company_id: company.id, actor_kind:, actor_id: actor.id, agent_id: agent&.id,
                                   path: request.fullpath, body: request.raw_post)
      end
      new(
        company:, actor:, actor_kind:, agent:, idempotency_key:,
        request_id: request.request_id,
        if_match: request.headers[IF_MATCH_HEADER].presence,
        pending_create_slot: slot
      )
    end

    # Pure: the digest that names one create sent without a key. Any
    # difference in company, actor, agent, path or body gives another slot, so
    # one user's identical save never shares another user's held key.
    # :reek:LongParameterList
    def self.pending_create_slot(company_id:, actor_kind:, actor_id:, agent_id:, path:, body:)
      Digest::SHA256.hexdigest([company_id, actor_kind, actor_id, agent_id, path, body].join(SLOT_SEPARATOR))
    end

    # :reek:LongParameterList
    def initialize(company:, actor:, actor_kind:, request_id:, agent: nil, idempotency_key: nil, if_match: nil,
                   pending_create_slot: nil)
      actor_kind = actor_kind.to_s
      raise ArgumentError, "unknown actor_kind #{actor_kind.inspect}" unless ACTOR_KINDS.include?(actor_kind)

      super
    end

    # What every forwarded and local key of this write is derived from: the
    # request's own Idempotency-Key when it sent one, so a client's retry under
    # a new request id forwards the same key and is replayed; otherwise the
    # request id. Keys are still derived per operation and entry, so one seed
    # never names two different writes.
    def key_seed
      idempotency_key || request_id
    end
  end
end
