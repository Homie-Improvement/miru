# frozen_string_literal: true

module Timekeeping
  # Reads the facts the Timekeeping service decides writes on: the company's
  # edit window, its users' roles, billable and membership facts for the
  # requested projects, and its agents with their users. Every query starts
  # from the company, so a project, user or agent of another company can never
  # appear. A requested project the company
  # does not own is reported in missing_project_ids exactly like an id that
  # does not exist, so the result never reveals another company's records.
  # The one exception is foreign_invoice_ids: it names which requested invoice
  # ids another company holds, as bare ids, so Timekeeping can refuse them
  # before it trusts its own stored operations.
  #
  # for_write reads the same facts scoped to the ids one entry write names, so
  # the monolith can sign them into that write's token and Timekeeping never
  # has to call back while the forwarding request holds a web thread.
  class ReferenceFacts
    # The roles that act for colleagues, as the entry API contract names them.
    PRIVILEGED_ROLES = YAML.safe_load_file(Rails.root.join("contracts/timekeeping/entry_api.yml"))
      .fetch("privileged_roles").freeze

    def self.call(company:, project_ids:, agent_ids: [], invoice_ids: [])
      new(company:, project_ids:, agent_ids:, invoice_ids:).call
    end

    # The facts one entry write is decided on, for the users, projects and
    # agents that write names. Must run inside the forwarding transaction, so
    # the agent rows it lists stay KEY SHARE locked until the forward ends.
    def self.for_write(company:, project_ids:, user_ids:, agent_ids:)
      new(company:, project_ids:, agent_ids:, user_ids:).write_facts
    end

    # The next mark of the monolith's timekeeping_fact_marks sequence. Entry
    # write facts and agent detaches both take theirs here, so Timekeeping
    # can order a write's facts against a detach. Sequences ignore rollbacks,
    # so every call gets a higher mark than any call before it, committed or
    # not.
    def self.next_fact_mark
      ActiveRecord::Base.connection.select_value(
        "SELECT nextval(pg_get_serial_sequence('timekeeping_fact_marks', 'id'))"
      ).to_i
    end

    # user_ids nil lists every employed user of the company; a list keeps only
    # those of its ids the company employs.
    def initialize(company:, project_ids:, agent_ids: [], invoice_ids: [], user_ids: nil)
      @company = company
      @requested_project_ids = Array(project_ids).map(&:to_i).uniq
      @requested_agent_ids = Array(agent_ids).map(&:to_i).uniq
      @requested_invoice_ids = Array(invoice_ids).map(&:to_i).uniq
      @requested_user_ids = user_ids&.map(&:to_i)&.uniq
    end

    def call
      {
        company_id: company.id,
        edit_days: company.timesheet_edit_days,
        users: user_facts,
        projects: projects.map { |project| project_facts(project) },
        missing_project_ids: requested_project_ids - projects.map(&:id),
        agents: agents(company.agents),
        owned_agent_ids: owned_agent_ids,
        invoices: owned_invoice_ids.map { |id| { id:, company_id: company.id } },
        foreign_invoice_ids: OwnedInvoices.held_by_others(company_id: company.id, invoice_ids: requested_invoice_ids)
      }
    end

    # The mark is taken before the agents are read. A detach takes its own
    # mark only after it holds the agent's row lock, so facts that list an
    # agent always carry a lower mark than any detach of it that had not
    # begun when they were read.
    def write_facts
      fact_mark = self.class.next_fact_mark
      listed_agents = agents(company.agents.where(id: requested_agent_ids))
      {
        edit_days: company.timesheet_edit_days,
        users: user_facts,
        projects: projects.map { |project| project_facts(project) },
        missing_project_ids: requested_project_ids - projects.map(&:id),
        agents: listed_agents,
        missing_agent_ids: requested_agent_ids - listed_agents.pluck(:id),
        fact_mark:
      }
    end

    private

      attr_reader :company, :requested_project_ids, :requested_agent_ids, :requested_invoice_ids, :requested_user_ids

      def user_facts
        user_ids.map { |id| { id:, role: role_from(held_role_names_by_user_id.fetch(id, [])) } }
      end

      # The requested ids the company owns, by the rule OwnedInvoices states.
      def owned_invoice_ids
        OwnedInvoices.ids(company_id: company.id, invoice_ids: requested_invoice_ids)
      end

      # The requested ids that are agents of the company, read without a row
      # lock. Unlike agents, it lists an agent whose destroy holds its row
      # lock: a detach-entries of that agent must still count it as the
      # company's own, so the detach keeps the marker that refuses later
      # entry writes naming it. Another company's agent is left out exactly
      # like an id no agent has.
      def owned_agent_ids
        return [] if requested_agent_ids.empty?

        company.agents.where(id: requested_agent_ids).order(:id).pluck(:id)
      end

      def project_facts(project)
        {
          id: project.id,
          company_id: company.id,
          billable: project.billable,
          member_user_ids: member_user_ids_by_project_id.fetch(project.id, [])
        }
      end

      # The agents of the relation, active or not: design rule S7 and the
      # projection ignore active, so an inactive agent still owns its entries.
      # Only id and user_id leave the monolith.
      #
      # An agent whose destroy holds its row lock (Gateway#detach_agent_entries
      # takes it before Timekeeping detaches its entries) is left out without
      # waiting, so facts never list an agent while its deletion may still
      # commit. Timekeeping relies on this to tell a detach whose deletion
      # rolled back from one that facts read earlier have not seen. KEY SHARE
      # does not conflict with ordinary agent updates or entry saves.
      def agents(relation)
        relation.order(:id).lock("FOR KEY SHARE SKIP LOCKED").pluck(:id, :user_id)
          .map { |id, user_id| { id:, user_id: } }
      end

      def projects
        @projects ||= company.projects.kept.where(id: requested_project_ids).order(:id).to_a
      end

      def user_ids
        @user_ids ||= begin
          employed = User.kept.where(id: company.employments.kept.select(:user_id))
          employed = employed.where(id: requested_user_ids) unless requested_user_ids.nil?
          employed.order(:id).pluck(:id)
        end
      end

      # The oldest owner or admin role the user holds in the company, matching
      # the monolith's has_role?(:owner | :admin, company) checks that let a
      # user act for colleagues; otherwise their oldest role there, as
      # User.primary_roles_for picks it.
      def role_from(held_role_names)
        held_role_names.find { |name| PRIVILEGED_ROLES.include?(name) } || held_role_names.first || User::DEFAULT_ROLE
      end

      # Each listed user's role names, oldest first. Only roles whose resource
      # is exactly this company count, so a role held in another company or a
      # global role never reaches a user's role here.
      def held_role_names_by_user_id
        @held_role_names_by_user_id ||= Role.where(resource: company)
          .joins(:users)
          .where(users: { id: user_ids })
          .order("roles.id")
          .pluck("users.id", "roles.name")
          .group_by(&:first)
          .transform_values { |pairs| pairs.map(&:last) }
      end

      def member_user_ids_by_project_id
        @member_user_ids_by_project_id ||= ProjectMember.kept
          .where(project_id: projects.map(&:id), user_id: user_ids)
          .order(:user_id)
          .distinct
          .pluck(:project_id, :user_id)
          .group_by(&:first)
          .transform_values { |pairs| pairs.map(&:last) }
      end
  end
end
