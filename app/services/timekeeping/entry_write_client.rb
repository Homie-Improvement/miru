# frozen_string_literal: true

require "net/http"

module Timekeeping
  # Forwards one entry create, update or destroy, or one bulk move or bulk
  # delete, to the Timekeeping service's entry API
  # (contracts/timekeeping/entry_api.yml) while Timekeeping owns the entries. Every HTTP call for these routes lives here, so callers see the
  # answered entry Hash or one of the errors below, never a Net:: exception.
  #
  # The token is minted for the context's actor, never for the entry's target
  # user, so Timekeeping decides with the signed-in user's own role. Error
  # messages carry only the route and status or the exception class: the
  # answer body may describe other users' data and is never passed on.
  #
  # It never retries. A call whose answer was lost may still have committed in
  # Timekeeping; a resend under the same client Idempotency-Key carries the
  # same forwarded key, so Timekeeping replays its answer instead of writing
  # twice. A create sent without a key reaches here under the key
  # Timekeeping::PendingCreateKeys gives it, which a try that did not succeed
  # keeps for the next try, so its resend under a new request id after a
  # failed answer is replayed too. Any other write without a key is seeded by its
  # request id (WriteContext#key_seed), so only a resend under the same
  # request id is replayed.
  # A committed destroy or bulk delete hides its entries from the lookup before
  # the write, so its resend goes through replay_destroy_entry or
  # replay_bulk_delete, which only ever read the stored answer.
  class EntryWriteClient
    ENTRIES_PATH = "/v1/companies/%<company_id>d/entries"
    ENTRY_PATH = "/v1/companies/%<company_id>d/entries/%<entry_id>d"
    BULK_MOVE_PATH = "/v1/companies/%<company_id>d/entries/bulk-move"
    BULK_DELETE_PATH = "/v1/companies/%<company_id>d/entries/bulk-delete"

    # Fixed namespace for the version 5 UUIDs used as Idempotency-Key values.
    IDEMPOTENCY_NAMESPACE = "6f1c2c1e-5d7a-4c55-9a0e-1b9e8f3d2a41"

    # The fields a web or mobile write may set, the same fields the entry
    # controller permits today. A web or mobile update sends only these:
    # source fields and user_id are left out so an edit never rewrites an
    # entry's recorded origin or moves it to another user.
    EDIT_FIELDS = %w[project_id duration work_date note bill_status].freeze

    # The entry's recorded origin. The CLI writes it on create and update, as
    # its controller always has; the agent writes it on create.
    SOURCE_FIELDS = %w[source source_metadata].freeze

    # What an agent create records about the agent and its run.
    AGENT_FIELDS = %w[agent_id proof_url proof_metadata external_run_id external_session_id].freeze

    # The fields each writer may forward, by WriteContext actor kind and
    # operation. Anything else a caller passes, such as user_id or
    # review_status, is never sent. A kind with no row (a service or an agent
    # destroy) forwards no entry write at all. An import never updates; its
    # create body comes from import_create_body, which adds the import's own
    # source to these fields.
    FORWARDED_FIELDS = {
      "user" => { create: EDIT_FIELDS, update: EDIT_FIELDS },
      "import" => { create: EDIT_FIELDS },
      "cli" => { create: EDIT_FIELDS + SOURCE_FIELDS, update: EDIT_FIELDS + SOURCE_FIELDS },
      "agent" => { create: EDIT_FIELDS + SOURCE_FIELDS + AGENT_FIELDS, update: EDIT_FIELDS }
    }.transform_values(&:freeze).freeze

    # The contract requires both source fields on create. A writer that does
    # not forward its own records a manual entry.
    CREATE_SOURCE = { "source" => "manual", "source_metadata" => {} }.freeze

    # Asks Timekeeping to answer a PATCH, a DELETE or a bulk delete only from
    # its stored receipt (contracts/timekeeping/entry_api.yml headers.idempotency_replay).
    REPLAY_ONLY_HEADER = "Idempotency-Replay"
    REPLAY_ONLY_VALUE = "only"

    # Sent as If-Match on a replay-only PATCH or DELETE. It is never a
    # version, so a Timekeeping instance that predates the replay header on
    # that route refuses the call as version_conflict instead of writing.
    REPLAY_ONLY_IF_MATCH = "replay-only"

    # Sent as Ownership-Generation on a replay-only bulk delete. The bulk
    # route never reads If-Match, but every Timekeeping instance checks the
    # generation before it writes, and this value is never a generation, so an
    # instance that predates bulk replay refuses the call as stale_generation
    # instead of discarding the entries it names.
    REPLAY_ONLY_GENERATION = "replay-only"

    # Sent by Timekeeping on an answer served from its stored receipt
    # (contracts/timekeeping/entry_api.yml rules.replayed_answer).
    REPLAYED_HEADER = "Idempotency-Replayed"
    REPLAYED_VALUE = "true"

    # A create's answered entry Hash, and whether Timekeeping served it from
    # a stored receipt. A replay has the same status and body as the first
    # answer, so the header is the only way to tell them apart. A Timekeeping
    # instance that predates the header never sends it, so its replays read as
    # first answers.
    CreateAnswer = Data.define(:row, :replayed)

    # Timekeeping could not be reached, refused the monolith's own token, or
    # answered something unexpected. A subclass of the read client's error, so
    # it renders as the same retryable 503.
    class Error < EntryApiClient::Error; end

    # Timekeeping refused the actor, or the actor cannot be given a token for
    # the company. Rendered as 403.
    class Forbidden < StandardError; end

    # The entry changed after it was looked up (If-Match no longer matches).
    # Nothing was written. Rendered as 409 version_conflict.
    class Conflict < StandardError; end

    # Timekeeping refused the write as malformed, such as credential_in_body or
    # a reused Idempotency-Key with a different body. Rendered as 422.
    class Rejected < StandardError; end

    # The Idempotency-Key was already used for a different request. Rendered
    # as 422 with reason idempotency_key_reused, so a client can tell it from
    # a malformed write.
    class KeyReused < Rejected; end

    # An employee's update of a locked entry (A6), refused with entry_locked.
    # Rendered as the same 422 locked error the legacy model validation gives
    # (docs/architecture/timekeeping-soa.md section 9.4).
    class Locked < Rejected; end

    # An update whose duration is above the bound the legacy model allows,
    # refused with duration_out_of_range. Rendered as the legacy model's own
    # 422 duration error.
    class DurationOutOfRange < Rejected; end

    # An update that leaves an unbilled entry on a non-billable project,
    # refused with unbilled_non_billable_project. Rendered as the legacy
    # model's own 422 billable-project error.
    class UnbilledNonBillableProject < Rejected; end

    # Errors raised by a 409 answer, by its reason. Any other 409 reason is a
    # conflict too.
    CONFLICT_ERRORS = { "stale_generation" => Gateway::StaleGeneration }.freeze

    # Errors raised by a 422 answer, by its reason. Any other 422 reason is a
    # rejection.
    REJECTED_ERRORS = {
      "idempotency_key_reused" => KeyReused,
      "entry_locked" => Locked,
      "duration_out_of_range" => DurationOutOfRange,
      "unbilled_non_billable_project" => UnbilledNonBillableProject
    }.freeze

    # Errors raised by every other non-2xx status. Any other 4xx is a
    # rejection, and anything else is an unavailable service.
    STATUS_ERRORS = { 401 => Error, 403 => Forbidden }.freeze

    def initialize(base_url: ENV[EntryApiClient::BASE_URL_ENV])
      @base_url = base_url.to_s
    end

    # Pure: the same request id, operation and entry id always give the same
    # key, and any difference gives a different key. A create has no entry id
    # yet and is keyed as "new".
    def self.idempotency_key(request_id:, operation:, entry_id: nil)
      Digest::UUID.uuid_v5(IDEMPOTENCY_NAMESPACE, "#{request_id}/#{operation}/#{entry_id || "new"}")
    end

    # Pure: the error an entry owner's refusal is raised as, by its status
    # and reason. Shared by Timekeeping's HTTP answers and the prepared
    # monolith's local owner, so both refusals render alike.
    def self.refusal_error(operation:, status:, reason:)
      return ActiveRecord::RecordNotFound.new("Couldn't find TimesheetEntry", "TimesheetEntry") if status == 404
      return CONFLICT_ERRORS.fetch(reason, Conflict).new if status == 409

      error_class = REJECTED_ERRORS[reason] if status == 422
      error_class ||= STATUS_ERRORS.fetch(status) { (400..499).cover?(status) ? Rejected : Error }
      error_class.new("Timekeeping entry #{operation} answered #{status}")
    end

    # Pure: the key of one bulk call, derived from the request id, the
    # operation and the set of entry ids, whatever their order. A resend that
    # names the same entries replays Timekeeping's stored answer. A resend
    # that names fewer, because some were already deleted, gets a new key and
    # writes the rest, instead of being refused as a reused key with a
    # different body.
    def self.bulk_idempotency_key(request_id:, operation:, entry_ids:)
      idempotency_key(request_id:, operation:, entry_id: entry_ids.map(&:to_i).sort.join(","))
    end

    # The create body for the writer of actor_kind. user and project are
    # records the caller already resolved inside the company, never raw
    # params.
    #
    # Timekeeping fingerprints the body as serialized, key order included, so
    # a retry must send its keys in the order the first attempt did. The
    # default source keys therefore come last, as they always have, and a
    # writer's own source values keep their place and win.
    def self.create_body(user:, project:, attributes:, actor_kind: "user")
      forwarded_fields(attributes, actor_kind:, operation: :create)
        .merge("project_id" => project.id, "user_id" => user.id)
        .merge(CREATE_SOURCE.deep_dup) { |_key, given, _default| given }
    end

    # The create body for an imported entry. Unlike create_body, it records
    # the import's own source ("source" and "source_metadata" of source), so
    # the entry keeps its origin, and bill_status is sent as given, billed
    # included, because an import writes each row's final status at once.
    def self.import_create_body(user:, project:, attributes:, source:)
      edit_fields(attributes)
        .merge("project_id" => project.id, "user_id" => user.id)
        .merge(source.to_h.deep_stringify_keys.slice("source", "source_metadata"))
    end

    # The body of one bulk call. Timekeeping fingerprints a body sent with no
    # Idempotency-Fingerprint as serialized, so the ids go in the order the
    # key reads them and project_id, for a move, comes last: a resend that
    # names the same entries in another order then sends the same body.
    def self.bulk_body(entry_ids:, project_id: nil)
      { "entry_ids" => entry_ids.sort_by(&:to_i), "project_id" => project_id }.compact
    end

    # Pure: the ids one write's signed facts must cover. users holds the
    # actor, the user the body names and the owner of every target entry, so
    # a manager's edit of a colleague's entry is decided on that colleague's
    # employment. projects and agents hold those the body names, the actor's
    # agent, and those the target entries hold now, as the caller's lookup
    # read them. targets respond to user_id, project_id and agent_id.
    def self.fact_scope(actor:, agent:, body:, targets:)
      fields = body.to_h
      {
        user_ids: id_list(actor.id, fields["user_id"], *targets.map(&:user_id)),
        project_ids: id_list(fields["project_id"], *targets.map(&:project_id)),
        agent_ids: id_list(agent&.id, fields["agent_id"], *targets.map(&:agent_id))
      }
    end

    # Pure: the digest Timekeeping takes of the body it receives, computed
    # over the JSON this client sends as Timekeeping parses it. A call with
    # no body sends none, which Timekeeping reads as an empty object.
    def self.body_digest(body)
      TimekeepingRules::RequestFingerprint.digest(JSON.parse(JSON.generate(body || {})))
    end

    # Pure: the distinct ids among values, skipping nil and anything that is
    # not a whole number.
    def self.id_list(*values)
      values.filter_map { |value| Integer(value.to_s, 10, exception: false) }.uniq
    end
    private_class_method :id_list

    # The EDIT_FIELDS of attributes, as sent.
    def self.edit_fields(attributes)
      forwarded_fields(attributes, actor_kind: "user", operation: :update)
    end

    # The fields of attributes the writer may forward for operation, as sent.
    # A form post carries every value as a string, and Timekeeping takes
    # duration only as a JSON number, so a numeric string is sent as the Float
    # the duration column would store. Any other duration is sent unchanged,
    # and Timekeeping refuses it.
    def self.forwarded_fields(attributes, actor_kind:, operation:)
      fields = attributes.to_h.stringify_keys.slice(*FORWARDED_FIELDS.fetch(actor_kind.to_s).fetch(operation))
      duration = fields["duration"]
      number = Float(duration, exception: false) if duration.is_a?(String)
      number.nil? ? fields : fields.merge("duration" => number)
    end

    # Every write below takes fingerprint, the digest of the request values
    # the body was built from (TimekeepingRules::RequestFingerprint). It is
    # sent as the Idempotency-Fingerprint header, so Timekeeping stores the
    # same fingerprint the prepared monolith's local owner computes and a
    # receipt either owner stored matches a retry after ownership moves.
    # With no fingerprint no header is sent, and Timekeeping hashes the body.
    #
    # targets are the entries a write changes, as the caller's lookup found
    # them, so its signed facts cover their owners, projects and agents
    # (fact_scope).

    # Returns a CreateAnswer. idempotency_key replaces the key derived from
    # the request, for a caller whose retries run under a new request id,
    # such as an import rerun, and must still be recognised as the same
    # create.
    # :reek:LongParameterList
    def create_entry(context:, generation:, body:, idempotency_key: nil, fingerprint: nil)
      path = format(ENTRIES_PATH, company_id: context.company.id)
      response = send_forward(Net::HTTP::Post, path, operation: "create", context:, generation:, body:, fingerprint:,
                                                     idempotency_key: idempotency_key || request_key(context, "create"))
      CreateAnswer.new(row: parse_answer(response, operation: "create"),
                       replayed: response[REPLAYED_HEADER] == REPLAYED_VALUE)
    end

    # Returns the updated entry Hash. Only the fields the context's writer may
    # forward on update are sent.
    # :reek:LongParameterList
    def update_entry(context:, generation:, entry_id:, version:, body:, fingerprint: nil, targets: [])
      path = format(ENTRY_PATH, company_id: context.company.id, entry_id:)
      fields = self.class.forwarded_fields(body, actor_kind: context.actor_kind, operation: :update)
      forward(Net::HTTP::Patch, path, operation: "update", context:, generation:, version:, fingerprint:,
                                      idempotency_key: request_key(context, "update", entry_id), body: fields,
                                      targets:)
    end

    # Returns the discarded entry Hash.
    # :reek:LongParameterList
    def destroy_entry(context:, generation:, entry_id:, version:, targets: [])
      path = format(ENTRY_PATH, company_id: context.company.id, entry_id:)
      forward(Net::HTTP::Delete, path, operation: "destroy", context:, generation:, version:,
                                       idempotency_key: request_key(context, "destroy", entry_id), targets:)
    end

    # Moves the entries to the project in one call and returns Timekeeping's
    # answer, whose "results" list each entry id as "moved" or "not_found".
    # entry_ids are ids the caller already resolved inside the company, never
    # raw params. A stale generation refuses the whole call.
    # :reek:LongParameterList
    def bulk_move(context:, generation:, entry_ids:, project_id:, fingerprint: nil, targets: [])
      path = format(BULK_MOVE_PATH, company_id: context.company.id)
      body = self.class.bulk_body(entry_ids:, project_id:)
      forward(Net::HTTP::Post, path, operation: "bulk_move", context:, generation:, fingerprint:,
                                     idempotency_key: bulk_key(context, "bulk_move", entry_ids), body:, targets:)
    end

    # Discards the entries in one call and returns Timekeeping's answer, whose
    # "results" list each entry id as "deleted" or "not_found". The same
    # rules as bulk_move apply to entry_ids and to a stale generation.
    # :reek:LongParameterList
    def bulk_delete(context:, generation:, entry_ids:, fingerprint: nil, targets: [])
      path = format(BULK_DELETE_PATH, company_id: context.company.id)
      forward(Net::HTTP::Post, path, operation: "bulk_delete", context:, generation:, fingerprint:,
                                     idempotency_key: bulk_key(context, "bulk_delete", entry_ids),
                                     body: self.class.bulk_body(entry_ids:), targets:)
    end

    # Returns the stored answer of a destroy this request's key already committed.
    # Timekeeping never deletes on this call: with no stored answer for the
    # same company, actor and key it answers 404, raised as RecordNotFound.
    def replay_destroy_entry(context:, generation:, entry_id:)
      path = format(ENTRY_PATH, company_id: context.company.id, entry_id:)
      forward(Net::HTTP::Delete, path, operation: "destroy", context:, generation:,
                                       idempotency_key: request_key(context, "destroy", entry_id),
                                       version: REPLAY_ONLY_IF_MATCH, replay_only: true)
    end

    # Returns the stored answer of an update this request's key already
    # committed. The key, fields and fingerprint are the ones update_entry
    # sends, so only an identical first attempt has a receipt to replay.
    # Timekeeping never writes on this call: with no stored answer it answers
    # 404 (RecordNotFound), with another request's receipt under the key 422
    # (KeyReused), and an instance that predates replay-only updates refuses
    # the fixed If-Match as a version conflict (Conflict). answer_fields names
    # the body's fields read from the entry as it is now, which Timekeeping
    # takes from the stored answer when it matches a receipt stored under the
    # first body's digest (contracts/timekeeping/entry_api.yml
    # headers.idempotency_answer_fields); with none no header is sent.
    # :reek:LongParameterList
    def replay_update_entry(context:, generation:, entry_id:, body:, fingerprint: nil, answer_fields: [], targets: [])
      path = format(ENTRY_PATH, company_id: context.company.id, entry_id:)
      fields = self.class.forwarded_fields(body, actor_kind: context.actor_kind, operation: :update)
      forward(Net::HTTP::Patch, path, operation: "update", context:, generation:, fingerprint:,
                                      idempotency_key: request_key(context, "update", entry_id),
                                      version: REPLAY_ONLY_IF_MATCH, body: fields, replay_only: true,
                                      answer_fields:, targets:)
    end

    # Returns the stored answer of a bulk delete this request's key already
    # committed over exactly these entry_ids. The key and body are the ones
    # bulk_delete sends for the same ids, so only a first attempt that named
    # these ids has a receipt to replay. Timekeeping never deletes on this
    # call: with no stored answer it answers 404, raised as RecordNotFound.
    def replay_bulk_delete(context:, entry_ids:, fingerprint: nil)
      path = format(BULK_DELETE_PATH, company_id: context.company.id)
      forward(Net::HTTP::Post, path, operation: "bulk_delete", context:, generation: REPLAY_ONLY_GENERATION,
                                     fingerprint:,
                                     idempotency_key: bulk_key(context, "bulk_delete", entry_ids),
                                     body: self.class.bulk_body(entry_ids:), replay_only: true)
    end

    private

      def request_key(context, operation, entry_id = nil)
        self.class.idempotency_key(request_id: context.key_seed, operation:, entry_id:)
      end

      def bulk_key(context, operation, entry_ids)
        self.class.bulk_idempotency_key(request_id: context.key_seed, operation:, entry_ids:)
      end

      # Returns the answered Hash of a successful call.
      # :reek:LongParameterList
      def forward(request_class, path, operation:, context:, generation:, idempotency_key:, version: nil, body: nil,
                  replay_only: false, fingerprint: nil, answer_fields: [], targets: [])
        response = send_forward(request_class, path, operation:, context:, generation:, idempotency_key:, version:,
                                                     body:, replay_only:, fingerprint:, answer_fields:, targets:)
        parse_answer(response, operation:)
      end

      # Returns the successful Net::HTTPResponse, so a caller can read its
      # headers as well as its body.
      # :reek:LongParameterList
      def send_forward(request_class, path, operation:, context:, generation:, idempotency_key:, version: nil,
                       body: nil, replay_only: false, fingerprint: nil, answer_fields: [], targets: [])
        raise Error, "#{EntryApiClient::BASE_URL_ENV} is not set" if @base_url.blank?

        request = request_class.new(URI.join(@base_url, path))
        request["Authorization"] = "Bearer #{token_for(context, body, targets)}"
        request["Ownership-Generation"] = generation.to_s
        request["Idempotency-Key"] = idempotency_key
        request["X-Request-Id"] = context.request_id.to_s
        optional_headers(version:, replay_only:, fingerprint:, answer_fields:).each { |name, value| request[name] = value }
        unless body.nil?
          request["Content-Type"] = "application/json"
          request.body = JSON.generate(body)
        end

        response = send_request(request)
        raise refusal_for(operation, response) unless response.is_a?(Net::HTTPSuccess)

        response
      rescue SystemCallError, IOError, Timeout::Error, SocketError, OpenSSL::SSL::SSLError, Net::ProtocolError => error
        raise Error, "Timekeeping entry #{operation} failed: #{error.class}"
      end

      # The headers a call sends only when it has their value.
      def optional_headers(version:, replay_only:, fingerprint:, answer_fields:)
        {
          "If-Match" => version&.to_s,
          REPLAY_ONLY_HEADER => (REPLAY_ONLY_VALUE if replay_only),
          TimekeepingRules::RequestFingerprint::HEADER => fingerprint,
          TimekeepingRules::AnswerFields::HEADER => answer_fields.join(TimekeepingRules::AnswerFields::SEPARATOR).presence
        }.compact
      end

      def parse_answer(response, operation:)
        JSON.parse(response.body)
      rescue JSON::ParserError => error
        raise Error, "Timekeeping entry #{operation} failed: #{error.class}"
      end

      # Every call mints its token from facts read for that call alone, inside
      # the caller's transaction, so a write is never decided on facts an
      # earlier write of the same client read. Timekeeping decides on these
      # signed facts and never calls back for them.
      def token_for(context, body, targets)
        company = context.company
        scope = self.class.fact_scope(actor: context.actor, agent: context.agent, body:, targets:)
        UserToken.mint(user: context.actor, company:, project_ids: scope.fetch(:project_ids), agent: context.agent,
                       facts: ReferenceFacts.for_write(company:, **scope),
                       body_digest: self.class.body_digest(body))
      rescue UserToken::NotInCompanyError, UserToken::AgentMismatchError => error
        raise Forbidden, "Timekeeping entry token refused: #{error.class}"
      rescue UserToken::MissingKeyError => error
        raise Error, "Timekeeping entry token unavailable: #{error.class}"
      end

      def refusal_for(operation, response)
        self.class.refusal_error(operation:, status: response.code.to_i, reason: reason_of(response))
      end

      # The contract's error bodies carry only a reason. Anything unreadable
      # counts as no reason.
      def reason_of(response)
        parsed = JSON.parse(response.body.to_s)
        parsed["reason"] if parsed.is_a?(Hash)
      rescue JSON::ParserError
        nil
      end

      def send_request(request)
        uri = request.uri
        Net::HTTP.start(uri.host, uri.port, use_ssl: uri.scheme == "https",
                                            open_timeout: EntryApiClient::TIMEOUT_SECONDS,
                                            read_timeout: EntryApiClient::TIMEOUT_SECONDS) do |http|
          http.request(request)
        end
      end
  end
end
