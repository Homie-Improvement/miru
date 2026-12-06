# frozen_string_literal: true

require "json"
require "tmpdir"

module TimekeepingDemo
  # The `bin/timekeeping-demo proof` run: every acceptance row of section 13 of
  # docs/architecture/timekeeping-soa.md, each shown by the live specs its
  # "Shown by" column names, run as child rspec processes against the local
  # demo runtime. AC4 restarts Timekeeping alone, runs the section 12.3
  # contract suite on both sides, then restarts the monolith alone and runs the
  # contract suite again.
  #
  # A row is green only when every one of its runs exited successfully and its
  # json report shows at least one example, no failure, no pending or skipped
  # example and no error outside an example: a live spec that skipped itself
  # proves nothing. A run whose spec file is missing fails its row without
  # starting rspec. Every row runs even after one fails, so one report names
  # every red row.
  #
  # The bin script loads no Rails, so this file uses only the standard library.
  module Proof
    EX_OK = 0
    EX_FAILURE = 1

    # app: which application's bundle and directory the child runs in.
    # paths: spec files or directories, relative to that application.
    # required: a file that must exist for the run to start, because a
    #   directory with no spec files in it would run nothing.
    # tag: an rspec tag filter, or nil.
    # setup: a command run first in the same bundle, or nil; the run fails
    #   without starting rspec when it fails.
    Run = Data.define(:label, :app, :paths, :required, :tag, :setup) do
      def argv(report_path)
        filter = tag ? ["--tag", tag] : []
        # The json formatter replaces the default one, so progress is named
        # again to keep rspec's failure details on stdout.
        ["rspec", *paths, *filter, "--format", "json", "--out", report_path, "--format", "progress"]
      end
    end
    Row = Data.define(:id, :criterion, :runs)

    def self.run_of(label, paths, app: :monolith, required: Array(paths).first, tag: nil, setup: nil)
      Run.new(label:, app:, paths: Array(paths), required:, tag:, setup:)
    end

    RESTART_SPEC = "spec/integration/timekeeping/independent_restart_spec.rb"
    # Timekeeping's own suite starts from its schema with no rows, as its CI
    # job gives it, while a live example leaves the Timekeeping test database
    # fenced at a later generation, so the schema is loaded again first.
    CONTRACT_RUNS = [
      run_of("monolith contract suite", "spec/contracts/timekeeping"),
      run_of("Timekeeping contract suite", "spec/contracts", app: :timekeeping, setup: %w[rails db:schema:load])
    ].freeze

    # One row per section 13 criterion, with the specs its "Shown by" column
    # names. Section 9.3 rows marked "Contract" are proved by the contract
    # suites, so AC6 runs them too.
    ROWS = [
      Row.new(id: "AC1", criterion: "end-to-end journey on both tenants", runs: [
                run_of("journey and section 12.5 cases", "spec/e2e/timekeeping",
                       required: "spec/e2e/timekeeping/journey_spec.rb")
              ]),
      Row.new(id: "AC2", criterion: "financial parity by snapshot", runs: [
                run_of("money guard", "spec/integration/timekeeping/money_guard_spec.rb")
              ]),
      Row.new(id: "AC3", criterion: "rollback and re-cutover keep every write, owner and receipt", runs: [
                run_of("alternating writers", "spec/integration/timekeeping/alternating_writers_spec.rb")
              ]),
      Row.new(id: "AC4", criterion: "independent deployment", runs: [
                run_of("restart Timekeeping alone", RESTART_SPEC, tag: "restarts:timekeeping"),
                *CONTRACT_RUNS,
                run_of("restart the monolith alone", RESTART_SPEC, tag: "restarts:monolith"),
                *CONTRACT_RUNS
              ]),
      Row.new(id: "AC5", criterion: "relay paused", runs: [
                run_of("relay paused", "spec/integration/timekeeping/relay_paused_spec.rb")
              ]),
      Row.new(id: "AC6", criterion: "failure cases", runs: [
                run_of("section 9.3 rows", "spec/integration/timekeeping/section_9_3_spec.rb"),
                run_of("interrupted handoff", "spec/integration/timekeeping/interrupted_handoff_spec.rb"),
                run_of("late and replayed delivery", "spec/integration/timekeeping/late_replay_spec.rb"),
                run_of("re-sent failed saves", "spec/integration/timekeeping/resend_after_failed_save_spec.rb"),
                *CONTRACT_RUNS
              ]),
      Row.new(id: "AC7", criterion: "tenant isolation and the single-writer guard", runs: [
                run_of("tenant guard", "spec/integration/timekeeping/tenant_guard_spec.rb"),
                run_of("single-writer guard", "spec/integration/timekeeping/single_writer_guard_spec.rb")
              ])
    ].freeze

    OWNER_STATE_KEY = "TIMEKEEPING_OWNER_STATE"
    LEDGER_PATH_KEY = "TIMEKEEPING_QUEUE_LEDGER_PATH"
    LEDGER_FILE = "queue_ledger.json"
    REPORT_FILE = "report.json"
    # Live examples run only with TIMEKEEPING_LIVE=1, and some skip theirs
    # while TIMEKEEPING_REGRESSION is set. Each live example names its own
    # owner state, and an empty one is refused outside a regression run, so
    # both keys are removed from the child (a nil value unsets an inherited
    # key in Process.spawn and system).
    CHILD_ENV = { "TIMEKEEPING_LIVE" => "1", "TIMEKEEPING_REGRESSION" => nil, OWNER_STATE_KEY => nil }.freeze

    # What one run showed. reason is nil for a green run.
    Outcome = Data.define(:label, :reason) do
      def green? = reason.nil?
    end

    module_function

    # The row whose id is exactly id, or nil. The match is case-sensitive, so
    # a mistyped id selects nothing rather than a row it was not meant to.
    def find_row(id)
      ROWS.find { |row| row.id == id }
    end

    # Runs every row in order and answers EX_OK only when every row is green.
    # The runner is called as runner.call(run, env:, argv:), runs
    # `bundle exec *argv` in the run's application, and counts as passed only
    # by returning true. exists answers whether a path, relative to the run's
    # application, is on disk.
    def run(runner:, exists:, rows: ROWS, out: $stdout)
      greens = rows.map do |row|
        outcomes = row.runs.map { |run| run_once(run, runner:, exists:) }
        out.puts row_line(row, outcomes)
        outcomes.all?(&:green?)
      end
      greens.all? ? EX_OK : EX_FAILURE
    end

    def run_once(run, runner:, exists:)
      return Outcome.new(label: run.label, reason: "missing #{run.required}") unless exists.call(run.app, run.required)

      Dir.mktmpdir("timekeeping-proof") do |dir|
        env = child_env(dir)
        if run.setup && !runner.call(run, env:, argv: run.setup).equal?(true)
          next Outcome.new(label: run.label, reason: "#{run.setup.join(' ')} failed")
        end

        report_path = File.join(dir, REPORT_FILE)
        passed = runner.call(run, env:, argv: run.argv(report_path)).equal?(true)
        Outcome.new(label: run.label, reason: verdict(passed, read_summary(report_path)))
      end
    end

    def child_env(dir)
      CHILD_ENV.merge(LEDGER_PATH_KEY => File.join(dir, LEDGER_FILE))
    end

    # nil when green, else the first reason the run is not.
    def verdict(passed, summary)
      case summary
      in String => unreadable then unreadable
      in { example_count: 0 } then "ran no example"
      in { failure_count: Integer => failures } if failures.positive? then "#{failures} failed"
      in { pending_count: Integer => pending } if pending.positive? then "#{pending} pending or skipped"
      in { errors_outside_of_examples_count: Integer => errors } if errors.positive? then "#{errors} errors outside examples"
      in Hash if !passed then "rspec exited non-zero"
      in Hash then nil
      end
    end

    # The report's summary hash, or a String saying why it cannot be read.
    def read_summary(path)
      return "no report at #{path}" unless File.exist?(path)

      # rspec writes the report as UTF-8; the launcher's default encoding can
      # be US-ASCII, which cannot read an example name holding a curly quote.
      case JSON.parse(File.read(path, encoding: Encoding::UTF_8), symbolize_names: true)
      in { summary: { example_count: Integer } => summary } then summary
      else "#{path} has no summary"
      end
    rescue JSON::ParserError => e
      "#{path} is not valid JSON: #{e.message}"
    rescue SystemCallError => e
      e.message
    end

    def row_line(row, outcomes)
      red = outcomes.reject(&:green?)
      status = red.empty? ? "green" : "RED (#{red.map { |outcome| "#{outcome.label}: #{outcome.reason}" }.join('; ')})"
      "#{row.id} #{row.criterion}: #{status}"
    end
  end
end
