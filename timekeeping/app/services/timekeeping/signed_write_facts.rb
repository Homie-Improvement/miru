# frozen_string_literal: true

module Timekeeping
  # The facts one user-delegated entry write is decided on, read from the
  # claims of the write token the monolith signed for that write
  # (Timekeeping::UserToken in the monolith, contracts/timekeeping/entry_api.yml
  # token_claims). The monolith reads them while it forwards the write, so
  # Timekeeping never calls back into the monolith while the forwarding
  # request waits, and a write is never decided on an older copy.
  #
  # The facts cover only the ids that write names: the acting user and any
  # user it names, the projects it names or stands on, and the agents it
  # names or stands on. A requested project or agent the company does not
  # own, or an agent whose deletion holds its row lock, is listed as missing.
  #
  # fact_mark is the monolith's mark taken when the facts were read; a
  # detach-entries that took a higher mark began after them
  # (Timekeeping::ServiceCommands.agent_detached?). body_digest, when
  # present, is the digest of the one body the token was signed for.
  class SignedWriteFacts < Data.define(:company_id, :edit_days, :users, :projects, :missing_project_ids, :agents,
                                       :missing_agent_ids, :fact_mark, :body_digest)
    User = Data.define(:id, :role)
    Project = Data.define(:id, :company_id, :billable)
    Agent = Data.define(:id, :user_id)

    # The facts the claims carry for the path company, or nil when any fact is
    # missing, of the wrong shape, or signed for another company. nil refuses
    # the write as reference_unavailable: a missing fact is never read as
    # "none".
    def self.from_claims(claims, company_id:)
      return unless claims.is_a?(Hash) && valid?(claims, company_id)

      new(
        company_id:,
        edit_days: claims["edit_days"],
        users: claims["users"].map { |user| User.new(id: user["id"], role: user["role"]) },
        projects: claims["projects"].map do |project|
          Project.new(id: project["id"], company_id: project["company_id"], billable: project["billable"])
        end,
        missing_project_ids: claims["missing_project_ids"],
        agents: claims["agents"].map { |agent| Agent.new(id: agent["id"], user_id: agent["user_id"]) },
        missing_agent_ids: claims["missing_agent_ids"],
        fact_mark: claims["fact_mark"],
        body_digest: claims["body_digest"]
      )
    end

    def self.valid?(claims, company_id)
      claims["company_id"] == company_id &&
        claims["edit_days"].is_a?(Integer) &&
        list_of?(claims["users"]) { |user| valid_user?(user) } &&
        list_of?(claims["projects"]) { |project| valid_project?(project, company_id) } &&
        id_list?(claims["missing_project_ids"]) &&
        list_of?(claims["agents"]) { |agent| valid_agent?(agent) } &&
        id_list?(claims["missing_agent_ids"]) &&
        claims["fact_mark"].is_a?(Integer) && claims["fact_mark"].positive? &&
        (!claims.key?("body_digest") || TimekeepingRules::RequestFingerprint::FORMAT.match?(claims["body_digest"].to_s))
    end

    def self.valid_user?(user)
      user.is_a?(Hash) && user["id"].is_a?(Integer) && user["role"].is_a?(String)
    end

    def self.valid_project?(project, company_id)
      project.is_a?(Hash) && project["id"].is_a?(Integer) && project["company_id"] == company_id &&
        [true, false].include?(project["billable"])
    end

    def self.valid_agent?(agent)
      agent.is_a?(Hash) && agent["id"].is_a?(Integer) && agent["user_id"].is_a?(Integer)
    end

    def self.id_list?(value)
      list_of?(value) { |id| id.is_a?(Integer) }
    end

    def self.list_of?(value, &valid)
      value.is_a?(Array) && value.all?(&valid)
    end

    private_class_method :valid?, :valid_user?, :valid_project?, :valid_agent?, :id_list?, :list_of?

    # Whether the token was signed for this body digest. A token without a
    # digest is bound to no body.
    def signed_for?(digest)
      body_digest.nil? || body_digest == digest
    end

    def user_ids
      users.map(&:id)
    end

    # Each listed agent id mapped to the user it belongs to.
    def agent_owners
      agents.to_h { |agent| [agent.id, agent.user_id] }
    end

    # Whether the monolith read this agent for the write, owned or missing.
    def agent_covered?(agent_id)
      agent_owners.key?(agent_id) || missing_agent_ids.include?(agent_id)
    end
  end
end
