# frozen_string_literal: true

# The timekeeping_arrange the shared contract examples call, for the real
# provider. Entries and reservations are seeded through the models, and the
# admitted generation through Timekeeping::Admission. Users, projects, agents
# and invoices live in the monolith, so they are kept in an in-memory catalogue
# that a WebMock stub of the reference endpoint serves.
# Tokens are RS256, signed with a key generated once per run.
class TimekeepingProviderArrange
  REFERENCE_URL = "http://reference.test"
  REFERENCE_HOST = %r{\A#{Regexp.escape(REFERENCE_URL)}(:80)?/}
  REFERENCE_PATH = %r{/internal/v1/companies/(?<company_id>\d+)/reference\z}
  EDIT_DAYS = 30
  TOKEN_LIFETIME = 5.minutes
  # Write tokens' fact marks start well above the small marks examples give
  # detach commands, so a token minted after such a detach reads as newer.
  FIRST_FACT_MARK = 1_000_000

  def self.signing_key
    @signing_key ||= OpenSSL::PKey::RSA.generate(2048)
  end

  attr_reader :current_generation

  def initialize(signing_key:, service_token:)
    @signing_key = signing_key
    @service_token = service_token
    @last_id = 0
    @users = {}
    @company_users = {}
    @company_projects = {}
    @billable_projects = {}
    @company_agents = {}
    @invoice_owners = {}
    @service_credentials = []
    @current_generation = 1
  end

  def company
    company_id = next_id
    @company_users[company_id] = []
    @company_projects[company_id] = []
    @company_agents[company_id] = []
    company_id
  end

  def user(company:, role:)
    user_id = next_id
    @users[user_id] = { company_id: company, role: }
    @company_users.fetch(company) << user_id
    user_id
  end

  # A user token that is signed when it is read as a string, and signed again
  # once the catalogue has changed since, so the write facts it carries are
  # the catalogue as it stands when an example sends it, the way the monolith
  # reads them for each write it forwards. An example usually takes the token
  # before it arranges the project its body names, as in
  # send_write(:post, path, token, body). While the catalogue stays the same,
  # every read gives the same string, so an example can quote it in a body.
  class ArrangedToken
    def initialize(catalogue_version:, &mint)
      @catalogue_version = catalogue_version
      @mint = mint
    end

    def to_s
      version = @catalogue_version.call
      @to_s = nil unless @signed_at_version == version
      @signed_at_version = version
      @to_s ||= @mint.call
    end
    alias to_str to_s

    def ==(other)
      to_s == other.to_s
    end

    def as_json(*)
      to_s
    end

    def to_json(*)
      to_s.to_json(*)
    end

    def respond_to_missing?(name, include_private = false)
      to_s.respond_to?(name, include_private) || super
    end

    def method_missing(name, ...)
      to_s.respond_to?(name) ? to_s.public_send(name, ...) : super
    end
  end

  # A write token carrying the write facts the monolith signs (see
  # ArrangedToken for when they are read): the company's users, projects and
  # agents, and every arranged project and agent of other companies as
  # missing, so an id any example names is covered as the monolith covers the
  # ids a body names. It carries no body_digest, so it is bound to no one
  # body. fact_mark rises with each token; facts overrides single claims, and
  # a nil value removes one.
  def token_for(user, **facts)
    claims = @users.fetch(user)
    ArrangedToken.new(catalogue_version: -> { @last_id }) do
      now = Time.now.to_i
      payload = { sub: user, company_id: claims[:company_id], role: claims[:role], iat: now,
                  exp: now + TOKEN_LIFETIME.to_i, jti: SecureRandom.uuid }
      payload.merge!(write_facts(claims[:company_id]), facts)
      JWT.encode(payload.compact, @signing_key, "RS256")
    end
  end

  # The next mark of the monolith's fact-mark sequence, which write tokens
  # and detach-entries commands both take, so the order they took them in
  # decides which detach refuses which write.
  def next_fact_mark
    @last_fact_mark = (@last_fact_mark || FIRST_FACT_MARK) + 1
  end

  def write_facts(company_id)
    company_agents = @company_agents.fetch(company_id, [])
    {
      edit_days: EDIT_DAYS,
      users: @company_users.fetch(company_id, []).map { |id| { id:, role: @users.fetch(id)[:role] } },
      projects: @company_projects.fetch(company_id, []).map do |id|
        { id:, company_id:, billable: @billable_projects.fetch(id), member: false }
      end,
      missing_project_ids: @company_projects.except(company_id).values.flatten,
      agents: company_agents,
      missing_agent_ids: @company_agents.except(company_id).values.flatten.pluck(:id),
      fact_mark: next_fact_mark
    }
  end

  # A service caller's credential. For a company it is a signed service token
  # bound to that company, listing the operations the examples name by route
  # (prepare, mark_billed, ...) as Timekeeping::ReservationAccess spells them.
  # Without a company it is a held credential. Either way the provider must
  # refuse a body that carries it.
  def service_identity(company:, name:, operations:)
    return held_credential(name) if company.nil?

    now = Time.now.to_i
    granted = operations.map { |operation| Timekeeping::ReservationAccess::ROUTE_OPERATIONS.fetch(operation.to_sym, operation) }
    JWT.encode({ typ: Timekeeping::ServiceTokenVerifier::TYPE, sub: name, company_id: company, operations: granted,
                 iat: now, exp: now + TOKEN_LIFETIME.to_i, jti: SecureRandom.uuid },
               @signing_key, Timekeeping::ServiceTokenVerifier::ALGORITHM)
  end

  def held_credential(name)
    credential = "#{name}-#{SecureRandom.hex(24)}"
    @service_credentials << credential
    ENV[Timekeeping::Environment::SERVICE_CREDENTIALS] = @service_credentials.join(",")
    credential
  end

  # A project of the company. billable is the flag the reference stub lists
  # for it, which S3 reads.
  def project(company:, billable: true)
    project_id = next_id
    @company_projects.fetch(company) << project_id
    @billable_projects[project_id] = billable
    project_id
  end

  # An agent of the company that belongs to user. Only arranged agents are
  # listed, so the reference stub never vouches for an agent nobody set up.
  def agent(company:, user:)
    agent_id = next_id
    @company_agents.fetch(company) << { id: agent_id, user_id: user }
    agent_id
  end

  # Records invoice_id as one of the company's invoices, so the reference
  # stub lists it for that company and no other. The monolith gives every
  # invoice one owner, so arranging one id for a second company raises.
  def invoice(company:, invoice_id:)
    owner = @invoice_owners.fetch(invoice_id, company)
    raise ArgumentError, "invoice #{invoice_id} is already arranged for company #{owner}" unless owner == company

    @invoice_owners[invoice_id] = company
    invoice_id
  end

  def entry(company:, user:, project:, **attributes)
    Entry.create!({
      company_id: company, user_id: user, project_id: project, work_date: "2026-03-02", duration: 90.0,
      note: "Design review", bill_status: "unbilled", source: "manual", source_metadata: {}
    }.merge(attributes)).id
  end

  def reserved_entry(company:, invoice_id:, state: "committed", disposition: "active", **attributes)
    invoice(company:, invoice_id:)
    entry_id = entry(company:, user: user(company:, role: "employee"), project: project(company:), **attributes)
    Reservation.create!(company_id: company, entry_id:, invoice_id:, state:, disposition:,
                        operation_id: SecureRandom.uuid, created_at: Time.current)
    entry_id
  end

  # The readers below answer from the database, so the shared examples see
  # exactly what the provider stored. locked comes from the same reservation
  # check the entry API uses.
  def entry_locked(entry_id)
    stored_entry(entry_id).fetch("locked")
  end

  def stored_entry(entry_id)
    Timekeeping::EntryPresenter.call(Entry.select("entries.*", Timekeeping::EntriesQuery::RESERVED).find(entry_id))
  end

  def outbox_size
    OutboxSnapshot.count
  end

  # How many idempotency receipts the company's service callers have stored,
  # so an example can show a refused command stored none.
  def stored_receipts(company:)
    ServiceIdempotencyReceipt.where(company_id: company).count
  end

  def reservations_for(entry_id)
    Reservation.where(entry_id:).order(:created_at, :invoice_id).pluck(:invoice_id, :state).map do |invoice_id, state|
      { "invoice_id" => invoice_id, "state" => state }
    end
  end

  # Admits writes at the new generation only. The generation is global, so
  # this covers every company, arranged or not.
  def set_generation(generation)
    Timekeeping::Admission.admit!(generation:)
    @current_generation = generation
  end

  # Serves the reference endpoint from the catalogue, answering only the
  # service token, as the monolith does.
  def stub_reference
    WebMock.stub_request(:get, REFERENCE_HOST).to_return do |request|
      path = REFERENCE_PATH.match(request.uri.path)
      next { status: 404, body: JSON.generate(reason: "not_found") } unless path
      next { status: 401, body: JSON.generate(reason: "unauthorized") } unless authorized?(request)

      company_id = Integer(path[:company_id], 10)
      { status: 200, headers: { "Content-Type" => "application/json" },
        body: JSON.generate(reference_facts(company_id, requested_ids(request, "project_ids"),
                                            requested_ids(request, "agent_ids"),
                                            requested_ids(request, "invoice_ids"))) }
    end
  end

  private

    def next_id
      @last_id += 1
    end


    def authorized?(request)
      request.headers["Authorization"] == "Bearer #{@service_token}"
    end

    def requested_ids(request, name)
      URI.decode_www_form(request.uri.query.to_s).to_h.fetch(name, "").split(",").map { |id| Integer(id, 10) }
    end

    def reference_facts(company_id, project_ids, agent_ids, invoice_ids)
      owned, missing = project_ids.partition { |id| @company_projects.fetch(company_id, []).include?(id) }
      company_agent_ids = @company_agents.fetch(company_id, []).pluck(:id)
      {
        company_id:,
        edit_days: EDIT_DAYS,
        users: @company_users.fetch(company_id, []).map { |id| { id:, role: @users.fetch(id)[:role] } },
        projects: owned.map { |id| { id:, company_id:, billable: @billable_projects.fetch(id), member_user_ids: [] } },
        missing_project_ids: missing,
        agents: @company_agents.fetch(company_id, []),
        owned_agent_ids: agent_ids.uniq.select { |id| company_agent_ids.include?(id) }.sort,
        invoices: invoice_ids.uniq.select { |id| @invoice_owners[id] == company_id }.sort
          .map { |id| { id:, company_id: } },
        foreign_invoice_ids: invoice_ids.uniq.select { |id| @invoice_owners.fetch(id, company_id) != company_id }.sort
      }
    end
end
