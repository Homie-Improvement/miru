# frozen_string_literal: true

require "rails_helper"

RSpec.describe Timekeeping::SignedWriteFacts do
  context "more tests 2" do
    it "from_claims refuses facts signed for another company and facts listing another company's project" do
      claims = {
        "sub" => 7, "company_id" => 3, "role" => "owner", "primary_role" => "owner", "purpose" => "write",
        "edit_days" => 30,
        "users" => [{ "id" => 7, "role" => "owner" }],
        "projects" => [{ "id" => 11, "company_id" => 3, "billable" => true, "member" => true }],
        "missing_project_ids" => [],
        "agents" => [],
        "missing_agent_ids" => [],
        "fact_mark" => 5,
        "body_digest" => "0" * 64
      }

      expect(described_class.from_claims(claims, company_id: 3)).not_to be_nil
      expect(described_class.from_claims(claims, company_id: 4)).to be_nil
      expect(described_class.from_claims(claims.merge("company_id" => 4), company_id: 3)).to be_nil

      foreign_project = claims.merge("projects" => [{ "id" => 11, "company_id" => 4, "billable" => true, "member" => true }])
      expect(described_class.from_claims(foreign_project, company_id: 3)).to be_nil
    end
  end

  context "more tests 3" do
    # Scenario: a token signed for company 3 is presented on company 4's path. Its facts must not decide
    # company 4's write, so they read as absent and the write is refused as reference_unavailable.
    it "reads no facts from claims signed for another company" do
      claims = {
        "sub" => 7, "company_id" => 3, "role" => "owner", "edit_days" => 30,
        "users" => [{ "id" => 7, "role" => "owner" }],
        "projects" => [{ "id" => 11, "company_id" => 3, "billable" => true, "member" => true }],
        "missing_project_ids" => [], "agents" => [], "missing_agent_ids" => [],
        "fact_mark" => 40, "body_digest" => "0" * 64
      }

      expect(described_class.from_claims(claims, company_id: 4)).to be_nil
      expect(described_class.from_claims(claims.merge("projects" => [{ "id" => 11, "company_id" => 4,
                                                                        "billable" => true, "member" => true }]),
                                         company_id: 3)).to be_nil
    end
  end

  context "more tests 4" do
    # Scenario: a token minted by a monolith that predates the new claims, or one with a claim of the
    # wrong type, must never be read as "no agents" or "no detach fence"; the write fails closed.
    it "reads no facts from a write token that lacks the fact mark or the agents claim" do
      claims = {
        "sub" => 7, "company_id" => 3, "role" => "owner", "edit_days" => 30,
        "users" => [{ "id" => 7, "role" => "owner" }],
        "projects" => [{ "id" => 11, "company_id" => 3, "billable" => true, "member" => true }],
        "missing_project_ids" => [], "agents" => [{ "id" => 91, "user_id" => 7 }], "missing_agent_ids" => [],
        "fact_mark" => 40, "body_digest" => "0" * 64
      }

      expect(described_class.from_claims(claims, company_id: 3)).not_to be_nil
      expect(described_class.from_claims(claims.except("fact_mark"), company_id: 3)).to be_nil
      expect(described_class.from_claims(claims.except("agents"), company_id: 3)).to be_nil
      expect(described_class.from_claims(claims.merge("agents" => [{ "id" => "91", "user_id" => 7 }]),
                                         company_id: 3)).to be_nil
    end
  end

  context "reading signed write facts" do
    let(:signed_claims) do
      {
        "sub" => 7, "company_id" => 3, "role" => "owner", "edit_days" => 30,
        "users" => [{ "id" => 7, "role" => "owner" }, { "id" => 8, "role" => "employee" }],
        "projects" => [{ "id" => 11, "company_id" => 3, "billable" => false, "member" => true }],
        "missing_project_ids" => [12], "agents" => [{ "id" => 91, "user_id" => 8 }], "missing_agent_ids" => [92],
        "fact_mark" => 40, "body_digest" => "a" * 64
      }
    end
    let(:signed_facts) { described_class.from_claims(signed_claims, company_id: 3) }

    it "lists the users, projects and agent owners the claims carry" do
      expect(signed_facts.user_ids).to eq([7, 8])
      expect(signed_facts.projects).to eq([described_class::Project.new(id: 11, company_id: 3, billable: false)])
      expect(signed_facts.missing_project_ids).to eq([12])
      expect(signed_facts.agent_owners).to eq(91 => 8)
      expect(signed_facts.fact_mark).to eq(40)
    end

    it "covers an agent the monolith read, listed or missing, and no other" do
      expect([91, 92, 93].map { |id| signed_facts.agent_covered?(id) }).to eq([true, true, false])
    end

    it "is signed for its own body digest only, and for any body when it names none" do
      expect(signed_facts.signed_for?("a" * 64)).to be(true)
      expect(signed_facts.signed_for?("b" * 64)).to be(false)
      expect(described_class.from_claims(signed_claims.except("body_digest"), company_id: 3).signed_for?("b" * 64))
        .to be(true)
    end

    it "reads no facts from a body digest that is not a SHA-256 hex digest, or a fact mark that is not positive" do
      expect(described_class.from_claims(signed_claims.merge("body_digest" => "short"), company_id: 3)).to be_nil
      expect(described_class.from_claims(signed_claims.merge("fact_mark" => 0), company_id: 3)).to be_nil
    end
  end
end
