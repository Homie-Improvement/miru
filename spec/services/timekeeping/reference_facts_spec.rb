# frozen_string_literal: true

require "rails_helper"

RSpec.describe Timekeeping::ReferenceFacts do
  let(:company_a) { create(:company, timesheet_edit_days: 7) }
  let(:company_b) { create(:company, timesheet_edit_days: 30) }
  let(:project_a) { create(:project, client: create(:client, company: company_a), billable: true) }
  let(:project_b) { create(:project, client: create(:client, company: company_b), billable: false) }
  let(:shared_user) { create(:user) }
  let(:a_only_user) { create(:user) }
  let(:b_only_user) { create(:user) }

  before do
    create(:employment, company: company_a, user: shared_user)
    create(:employment, company: company_b, user: shared_user)
    create(:employment, company: company_a, user: a_only_user)
    create(:employment, company: company_b, user: b_only_user)
    shared_user.add_role(:admin, company_a)
    shared_user.add_role(:manager, company_b)
    b_only_user.add_role(:owner, company_b)
    create(:project_member, project: project_a, user: shared_user)
    create(:project_member, project: project_b, user: b_only_user)
  end

  def facts_for_a(project_ids)
    described_class.call(company: company_a, project_ids:)
  end

  it "reports another company's project as missing and carries none of its facts" do
    facts = facts_for_a([project_a.id, project_b.id])

    expect(facts[:projects].pluck(:id)).to eq([project_a.id])
    expect(facts[:missing_project_ids]).to eq([project_b.id])
    serialized = JSON.generate(facts)
    expect(serialized).not_to include(%("company_id":#{company_b.id}))
    expect(facts[:projects].flat_map { |project| project[:member_user_ids] }).not_to include(b_only_user.id)
    expect(facts[:projects].pluck(:billable)).to eq([true])
  end

  it "reports a nonexistent project id the same way as a foreign one" do
    nonexistent_id = Project.maximum(:id).to_i + 1000
    foreign = facts_for_a([project_b.id])
    nonexistent = facts_for_a([nonexistent_id])

    expect(foreign.except(:missing_project_ids)).to eq(nonexistent.except(:missing_project_ids))
    expect(foreign[:missing_project_ids]).to eq([project_b.id])
    expect(nonexistent[:missing_project_ids]).to eq([nonexistent_id])
    expect(foreign[:projects]).to eq([])
  end

  it "gives a user in two companies only the named company's role" do
    users = facts_for_a([]).fetch(:users).to_h { |user| [user[:id], user[:role]] }

    expect(users[shared_user.id]).to eq("admin")
    expect(described_class.call(company: company_b, project_ids: [])[:users])
      .to include({ id: shared_user.id, role: "manager" })
  end

  it "leaves out users who are not employed in the named company" do
    user_ids = facts_for_a([])[:users].pluck(:id)

    expect(user_ids).to contain_exactly(shared_user.id, a_only_user.id)
    expect(user_ids).not_to include(b_only_user.id)
  end

  it "gives a user with no role in the company the default employee role" do
    expect(facts_for_a([])[:users]).to include({ id: a_only_user.id, role: "employee" })
  end

  it "leaves out users whose employment in the company is discarded" do
    company_a.employments.find_by(user: a_only_user).discard!

    expect(facts_for_a([])[:users].pluck(:id)).not_to include(a_only_user.id)
  end

  it "does not report a discarded project" do
    project_a.discard!

    facts = facts_for_a([project_a.id])

    expect(facts[:projects]).to eq([])
    expect(facts[:missing_project_ids]).to eq([project_a.id])
  end

  it "does not report a discarded membership" do
    ProjectMember.find_by(project: project_a, user: shared_user).discard!

    expect(facts_for_a([project_a.id])[:projects].first[:member_user_ids]).to eq([])
  end

  it "leaves out memberships of users not employed in the company, even on its own project" do
    company_a.employments.find_by(user: a_only_user).discard!
    create(:project_member, project: project_a, user: a_only_user)
    create(:project_member, project: project_a, user: b_only_user)

    expect(facts_for_a([project_a.id])[:projects].first[:member_user_ids]).to eq([shared_user.id])
  end

  it "returns the named company's edit window and billable values" do
    facts = facts_for_a([project_a.id])

    expect(facts).to include(company_id: company_a.id, edit_days: 7)
    expect(facts[:projects]).to eq(
      [{ id: project_a.id, company_id: company_a.id, billable: true, member_user_ids: [shared_user.id] }]
    )
  end

  it "holds no pay rate, email or name" do
    serialized = JSON.generate(facts_for_a([project_a.id]))

    expect(serialized).not_to include("hourly_rate")
    expect(serialized).not_to include(shared_user.email)
    expect(serialized).not_to include(shared_user.first_name)
    expect(serialized).not_to include(project_a.name)
  end

  context "more tests 2" do
    it "for_write leaves out another company's user, project and agent named by one write" do
      foreign_agent = create(:agent, company: company_b, user: b_only_user, name: "Agent of company B only")

      facts = described_class.for_write(company: company_a, project_ids: [project_b.id],
                                        user_ids: [a_only_user.id, b_only_user.id], agent_ids: [foreign_agent.id])

      expect(facts[:users].pluck(:id)).to eq([a_only_user.id])
      expect(facts[:projects]).to eq([])
      expect(facts[:missing_project_ids]).to eq([project_b.id])
      expect(facts[:agents]).to eq([])
      expect(facts[:missing_agent_ids]).to eq([foreign_agent.id])
      expect(JSON.generate(facts)).not_to include(%("company_id":#{company_b.id}))
    end
  end

  context "more tests 3" do
    it "for_write gives a user in two companies only the named company's role and edit window" do
      facts = described_class.for_write(company: company_b, project_ids: [], user_ids: [shared_user.id], agent_ids: [])

      expect(facts[:edit_days]).to eq(30)
      expect(facts[:users]).to eq([{ id: shared_user.id, role: "manager" }])
    end
  end
end

# Generated by Descant: acceptance tests below.
RSpec.describe Timekeeping::ReferenceFacts, "agents" do
  # The issue asks "the reference endpoint (contracts/timekeeping/reference.yml
  # and the monolith's reference controller) to return the company's agents
  # with their users".
  # A user employed in two companies has an agent in each; only the named company's agent may appear.
  it "lists the company's agents in id order, inactive ones included, as id and user_id only, and none of another company's" do
    company_a = create(:company)
    company_b = create(:company)
    shared_user = create(:user)
    create(:employment, company: company_a, user: shared_user)
    create(:employment, company: company_b, user: shared_user)
    active_agent = create(:agent, company: company_a, user: shared_user, name: "Agent of company A")
    inactive_agent = create(:agent, company: company_a, name: "Idle agent", active: false)
    foreign_agent = create(:agent, company: company_b, user: shared_user, name: "Agent of company B")

    facts = described_class.call(company: company_a, project_ids: [])

    expect(facts[:agents]).to eq([
      { id: active_agent.id, user_id: shared_user.id },
      { id: inactive_agent.id, user_id: inactive_agent.user_id }
    ].sort_by { |agent| agent[:id] })
    expect(facts[:agents].pluck(:id)).not_to include(foreign_agent.id)
    expect(JSON.generate(facts)).not_to include("Agent of company", "Idle agent")
  end

  it "lists no agents for a company that has none" do
    expect(described_class.call(company: create(:company), project_ids: [])[:agents]).to eq([])
  end
end

RSpec.describe Timekeeping::ReferenceFacts, "agents under deletion", committed_data: true do
  # Timekeeping tells a detach whose agent deletion rolled back from one that
  # earlier facts missed only if facts never list an agent while its destroy
  # holds the agent row lock (Gateway#detach_agent_entries locks it first).
  it "leaves out, without waiting, an agent whose row another transaction holds FOR UPDATE, and lists it again once released" do
    company = create(:company)
    locked_agent = create(:agent, company:)
    other_agent = create(:agent, company:)
    locked = Queue.new
    release = Queue.new
    holder = committed_data_thread do
      ActiveRecord::Base.transaction do
        Agent.lock.find(locked_agent.id)
        locked << true
        release.pop
      end
    end

    begin
      expect(locked.pop(timeout: 10)).to be(true)
      during = described_class.call(company:, project_ids: [])[:agents].pluck(:id)
      expect(during).to eq([other_agent.id])
    ensure
      release << true
      holder.join(10)
    end

    expect(described_class.call(company:, project_ids: [])[:agents].pluck(:id))
      .to eq([locked_agent.id, other_agent.id].sort)
  end

  # A detach-entries runs while the agent's destroy holds this lock, and must
  # still see the agent as the company's own to keep its delete marker.
  it "lists in owned_agent_ids, without waiting, a requested agent whose row another transaction holds FOR UPDATE" do
    company = create(:company)
    locked_agent = create(:agent, company:)
    foreign_agent = create(:agent, company: create(:company))
    locked = Queue.new
    release = Queue.new
    holder = committed_data_thread do
      ActiveRecord::Base.transaction do
        Agent.lock.find(locked_agent.id)
        locked << true
        release.pop
      end
    end

    begin
      expect(locked.pop(timeout: 10)).to be(true)
      facts = Timeout.timeout(5) do
        described_class.call(company:, project_ids: [], agent_ids: [locked_agent.id, foreign_agent.id])
      end
      expect(facts[:owned_agent_ids]).to eq([locked_agent.id])
      expect(facts[:agents].pluck(:id)).not_to include(locked_agent.id)
    ensure
      release << true
      stop_committed_data_threads(holder, wait: 10)
    end
  end

  # A write naming the agent being deleted must be refused, so its signed
  # facts list that agent as missing rather than as the company's own.
  it "for_write lists, without waiting, a requested agent whose row another transaction holds FOR UPDATE as missing" do
    company = create(:company)
    locked_agent = create(:agent, company:)
    free_agent = create(:agent, company:)
    locked = Queue.new
    release = Queue.new
    holder = committed_data_thread do
      ActiveRecord::Base.transaction do
        Agent.lock.find(locked_agent.id)
        locked << true
        release.pop
      end
    end

    begin
      expect(locked.pop(timeout: 10)).to be(true)
      facts = Timeout.timeout(5) do
        described_class.for_write(company:, project_ids: [], user_ids: [],
                                  agent_ids: [locked_agent.id, free_agent.id])
      end
      expect(facts[:agents]).to eq([{ id: free_agent.id, user_id: free_agent.user_id }])
      expect(facts[:missing_agent_ids]).to eq([locked_agent.id])
    ensure
      release << true
      stop_committed_data_threads(holder, wait: 10)
    end
  end
end

RSpec.describe Timekeeping::ReferenceFacts, "write facts" do
  let(:write_facts_company) { create(:company) }

  it "for_write gives every read a strictly higher fact mark" do
    marks = Array.new(3) do
      described_class.for_write(company: write_facts_company, project_ids: [], user_ids: [], agent_ids: [])[:fact_mark]
    end

    expect(marks).to eq(marks.sort)
    expect(marks.uniq.size).to eq(3)
  end

  it "for_write lists only the users and agents it is asked for, while call still lists every one" do
    named, other = Array.new(2) do
      create(:user).tap { |member| create(:employment, company: write_facts_company, user: member) }
    end
    named_agent = create(:agent, company: write_facts_company, user: named)
    other_agent = create(:agent, company: write_facts_company, user: other)

    scoped = described_class.for_write(company: write_facts_company, project_ids: [], user_ids: [named.id],
                                       agent_ids: [named_agent.id])
    full = described_class.call(company: write_facts_company, project_ids: [])

    expect(scoped[:users].pluck(:id)).to eq([named.id])
    expect(scoped[:agents].pluck(:id)).to eq([named_agent.id])
    expect(full[:users].pluck(:id)).to eq([named.id, other.id].sort)
    expect(full[:agents].pluck(:id)).to eq([named_agent.id, other_agent.id].sort)
  end
end

RSpec.describe Timekeeping::ReferenceFacts, "role selection" do
  # "Make `ReferenceFacts` serve each user's role with the same rule, so the token and the reference endpoint still agree on a user's role in a company."
  # "Fall back to the reference role when the user holds neither."
  # "Roles held in another company, and global roles, must still never reach the token."
  # Rolify keeps one roles row per name and company, shared by every holder,
  # so the order of owner and admin is the order those rows were created in
  # the company. Every example gets fresh companies from `let`, so each row,
  # and each order of owner and admin, is built in a company of its own.
  let(:served_company) { create(:company) }
  let(:other_company) { create(:company) }

  def served_member(*roles)
    create(:user).tap do |member|
      create(:employment, company: served_company, user: member)
      roles.each { |role| member.add_role(role, served_company) }
    end
  end

  def other_company_member(other_role)
    create(:user).tap do |member|
      create(:employment, company: other_company, user: member)
      member.add_role(other_role, other_company)
    end
  end

  def served_users
    described_class.call(company: served_company, project_ids: [])[:users]
  end

  # A row's role is nil when the user must be left out of the served users.
  # Every row also lists a roleless bystander, so a row that expects its user
  # to be left out still fails if the company's users go missing altogether.
  [
    { case: "an employee who later holds owner", role: "owner", member: -> { served_member(:employee, :owner) } },
    { case: "a user who holds owner and then admin", role: "owner", member: -> { served_member(:owner, :admin) } },
    { case: "a user who holds admin and then owner", role: "admin", member: -> { served_member(:admin, :owner) } },
    { case: "a manager only", role: "manager", member: -> { served_member(:manager) } },
    { case: "a global admin", role: "employee",
      member: -> { served_member(:employee).tap { |member| member.add_role(:admin) } } },
    { case: "an employee who is admin only in another company", role: "employee",
      member: lambda {
        served_member(:employee).tap do |member|
          create(:employment, company: other_company, user: member)
          member.add_role(:admin, other_company)
        end
      } },
    { case: "an owner only in another company with no employment here", role: nil,
      member: -> { other_company_member(:owner) } },
    { case: "an admin here with no employment", role: nil,
      member: -> { create(:user).tap { |member| member.add_role(:admin, served_company) } } },
    { case: "an admin here whose employment is discarded", role: nil,
      member: lambda {
        served_member(:admin).tap { |member| served_company.employments.find_by(user: member).discard! }
      } },
    { case: "an employee who later holds owner and then admin", role: "owner",
      member: -> { served_member(:employee, :owner, :admin) } }
  ].each do |row|
    expected = row[:role] ? "serves #{row[:role]}" : "leaves out the user"
    it "#{expected} for #{row[:case]}" do
      bystander = served_member
      member = instance_exec(&row[:member])

      expected_users = [{ id: bystander.id, role: "employee" }]
      expected_users << { id: member.id, role: row[:role] } if row[:role]
      expect(served_users).to match_array(expected_users)
    end
  end

  # Holders of different privileged roles share one call, so a lookup that
  # mixes up roles between users in the batch fails here. Each user holds at
  # most one privileged role, so one company is enough.
  it "serves each user in one batch their own role and lists no role holder without employment" do
    admin = served_member(:employee, :admin)
    owner = served_member(:employee, :owner)
    colleague = served_member(:employee)
    colleague.add_role(:admin, other_company)
    outsider_admin = other_company_member(:employee)
    outsider_admin.add_role(:admin, served_company)

    expect(served_users).to contain_exactly(
      { id: admin.id, role: "admin" },
      { id: owner.id, role: "owner" },
      { id: colleague.id, role: "employee" }
    )
  end

  it "keeps the oldest role as the primary role of an employee who later holds owner" do
    employee_first_owner = served_member(:employee, :owner)

    expect(served_users).to eq([{ id: employee_first_owner.id, role: "owner" }])
    expect(User.primary_roles_for(served_company, [employee_first_owner.id]))
      .to eq(employee_first_owner.id => "employee")
  end
end
