# frozen_string_literal: true

module Timekeeping
  # The entry list a user reads right after writing
  # (docs/architecture/timekeeping-soa.md section 3.3). It reads the current
  # owner, never the timesheet_entries projection once that is only a copy,
  # so a new entry shows at once even while snapshot delivery is paused.
  #
  # Each call reads exactly one store, chosen by Timekeeping::EntryOwner, and
  # never merges stores or falls back to another: a stale or partial list
  # would look current to the user.
  #
  # Every store's answer comes back as TimesheetEntry records with project,
  # client, user and agent loaded, newest work_date first, so
  # TimesheetEntriesPresenter renders them exactly as it renders
  # timesheet_entries rows.
  module EntryReader
    module_function

    # acting_user_id names who is reading, which can differ from user_id when
    # an owner or admin reads another user's entries, including a user who has
    # since left the company. It defaults to the user being read.
    def list(company_id:, user_id:, from:, to:, acting_user_id: user_id, ownership: TimekeepingOwnership.current,
             timekeeping_client: EntryApiClient.new)
      company = Company.find(company_id)

      case EntryOwner.for(ownership)
      when :legacy
        legacy_entries(company:, user_id:, from:, to:)
      when :prepared
        rows = LocalEntry.where(company_id:, user_id:, discarded_at: nil, work_date: from..to).map(&:attributes)
        hydrate(rows, company:, user_id:)
      when :timekeeping
        hydrate(timekeeping_client.list_entries(company_id:, user_id:, from:, to:, acting_user_id:), company:, user_id:)
      end
    end

    # The answer of list_for_projects. entries holds the kept entries of the
    # projects; user_ids holds every user with a kept entry there, read before
    # any narrowing, so a filter never shrinks the list of users to filter by.
    ProjectEntries = Data.define(:entries, :user_ids)

    # Every kept entry of the company in the given projects, from every user,
    # for reads that span a client's projects, such as invoice candidate
    # selection, which decides money and so must read the owner (section 3.3).
    # Like list, it reads exactly one store and never merges or falls back.
    #
    # narrow_to is a where-hash on entry columns. The stores that are database
    # tables apply it in their query, so a request does not load a client's
    # whole history. Timekeeping is read in one company-wide request, then
    # narrowed here to the projects only: the caller must still apply its own
    # conditions to every entry it gets back.
    def list_for_projects(company_id:, project_ids:, acting_user_id:, narrow_to: {},
                          ownership: TimekeepingOwnership.current, timekeeping_client: EntryApiClient.new)
      company = Company.find(company_id)
      project_ids = project_ids.to_a

      case EntryOwner.for(ownership)
      when :legacy
        kept = TimesheetEntry.kept.where(company_id:, project_id: project_ids)
        ProjectEntries.new(entries: kept.where(narrow_to).includes(:user, project: :client).to_a,
                           user_ids: kept.distinct.pluck(:user_id))
      when :prepared
        kept = LocalEntry.where(company_id:, project_id: project_ids, discarded_at: nil)
        rows = kept.with_reserved.where(narrow_to)
          .map { |entry| entry.attributes.except("reserved").merge("locked" => entry.reserved) }
        ProjectEntries.new(entries: hydrate_rows(rows, company:, project_ids:), user_ids: kept.distinct.pluck(:user_id))
      when :timekeeping
        entries = hydrate_rows(timekeeping_client.list_company_entries(company_id:, acting_user_id:),
                               company:, project_ids:)
        ProjectEntries.new(entries:, user_ids: entries.map(&:user_id).uniq)
      end
    end

    def legacy_entries(company:, user_id:, from:, to:)
      TimesheetEntry.kept.where(user_id:).includes(:user, project: :client)
        .in_workspace(company)
        .during(from, to)
    end

    # As hydrate_rows for one user's entries: rows of any other user are dropped.
    def hydrate(rows, company:, user_id:)
      hydrate_rows(rows.select { |row| row["user_id"] == user_id }, company:)
    end

    # Builds read-only, unsaved TimesheetEntry records from an owner's entry
    # Hashes. A row is dropped when it names another company, a project
    # outside project_ids (when given), or a project or user that is not this
    # company's: the owner's answer is not trusted to stay inside the
    # company, and an unscoped lookup by id would show another company's
    # project or user name. Associations are set from company-scoped lookups,
    # so nothing loads by a bare id later.
    def hydrate_rows(rows, company:, project_ids: nil)
      rows = rows.select do |row|
        row["company_id"] == company.id && row["discarded_at"].nil? &&
          (project_ids.nil? || project_ids.include?(row["project_id"]))
      end
      projects = company.projects.includes(:client).where(id: rows.pluck("project_id")).index_by(&:id)
      users = company.users.where(id: rows.pluck("user_id")).index_by(&:id)
      agents = company.agents.where(id: rows.pluck("agent_id").compact).index_by(&:id)

      rows.filter_map do |row|
        project = projects[row["project_id"]]
        user = users[row["user_id"]]
        next unless project && user

        build_entry(row, project:, user:, agent: agents[row["agent_id"]])
      end.sort_by { |entry| [entry.work_date, entry.id] }.reverse
    end

    # As hydrate for one row whose user and project the caller already holds,
    # resolved inside the company, so a forwarded write does not read them
    # again for every row of an import. The row is checked as hydrate checks
    # it; one naming an agent is hydrated in full, so its agent is read as
    # hydrate reads it. Answers nil when the row does not match.
    def hydrate_known(row, company:, user:, project:)
      return hydrate([row], company:, user_id: user.id).first if row["agent_id"]
      return unless row.values_at("company_id", "user_id", "project_id") == [company.id, user.id, project.id]
      return unless row["discarded_at"].nil?

      build_entry(row, project:, user:, agent: nil)
    end

    def build_entry(row, project:, user:, agent:)
      TimesheetEntry.new(row.slice(*TimesheetEntry.attribute_names)).tap do |entry|
        entry.association(:project).target = project
        entry.association(:user).target = user
        entry.association(:agent).target = agent
        entry.readonly!
      end
    end
  end
end
