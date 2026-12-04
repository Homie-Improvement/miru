# frozen_string_literal: true

require "rails_helper"
require "yaml"

RSpec.describe "Money guard workflow" do
  # "The check runs in CI on every pull request that touches timekeeping or invoice rendering."
  describe "guard for the money guard workflow's trigger and step" do
    let(:money_guard_workflow) do
      YAML.safe_load_file(Rails.root.join(".github/workflows/money_guard.yml"), aliases: true)
    end
    let(:money_guard_required_paths) do
      %w[
        app/views/pdfs/** app/views/layouts/pdf* app/services/pdf_generation/** app/models/invoice*.rb
        app/presenters/invoice_line_item_presenter.rb app/services/format_amount_service.rb
        app/services/invoice_payment/pdf_generation.rb
        lib/timekeeping/** app/services/timekeeping/** app/models/timekeeping*.rb timekeeping/**
      ]
    end
    let(:money_guard_spec_path) { "spec/integration/timekeeping/money_guard_spec.rb" }

    # Returns one message per way the workflow could leave a qualifying pull request without a live money guard run.
    def money_guard_workflow_problems(workflow)
      pull_request = workflow.fetch(true) { workflow["on"] }.fetch("pull_request", nil) || {}
      problems = []
      problems << "pull_request is limited to some branches" if pull_request.key?("branches")
      (money_guard_required_paths - Array(pull_request["paths"])).each { |path| problems << "#{path} is not a trigger path" }

      guard_jobs = workflow.fetch("jobs").values.select do |job|
        Array(job["steps"]).any? { |step| step["run"].to_s.include?(money_guard_spec_path) }
      end
      problems << "no step runs #{money_guard_spec_path}" if guard_jobs.empty?
      guard_jobs.each do |job|
        problems << "the guard job does not set TIMEKEEPING_LIVE to 1" unless job.dig("env", "TIMEKEEPING_LIVE") == "1"
        problems << "the guard job runs only under a condition" if job.key?("if")
      end
      problems
    end

    it "finds no problem in the real workflow" do
      expect(money_guard_workflow_problems(money_guard_workflow)).to be_empty
    end

    it "reports a branches filter added to the pull_request trigger" do
      money_guard_workflow.fetch(true) { money_guard_workflow["on"] }.fetch("pull_request")["branches"] = ["main"]

      expect(money_guard_workflow_problems(money_guard_workflow)).to eq(["pull_request is limited to some branches"])
    end

    it "reports an invoice rendering path dropped from the trigger" do
      paths = money_guard_workflow.fetch(true) { money_guard_workflow["on"] }.fetch("pull_request").fetch("paths")
      paths.delete("app/views/layouts/pdf*")

      expect(money_guard_workflow_problems(money_guard_workflow)).to eq(["app/views/layouts/pdf* is not a trigger path"])
    end

    it "reports the step that runs the money guard deleted" do
      money_guard_workflow.fetch("jobs").each_value do |job|
        job.fetch("steps").reject! { |step| step["run"].to_s.include?(money_guard_spec_path) }
      end

      expect(money_guard_workflow_problems(money_guard_workflow)).to eq(["no step runs #{money_guard_spec_path}"])
    end

    it "reports the live flag removed from the guard job" do
      money_guard_workflow.fetch("jobs").each_value { |job| job.fetch("env", {}).delete("TIMEKEEPING_LIVE") }

      expect(money_guard_workflow_problems(money_guard_workflow)).to eq(
        ["the guard job does not set TIMEKEEPING_LIVE to 1"]
      )
    end
  end
end
