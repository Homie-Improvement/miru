# frozen_string_literal: true

require "rails_helper"
require "json"
require "stringio"
require "tmpdir"

RSpec.describe TimekeepingDemo::Proof do
  # A runner that writes the json report rspec would write and answers
  # passed, recording each call.
  def fake_runner(calls, summary: { example_count: 3, failure_count: 0, pending_count: 0,
                                    errors_outside_of_examples_count: 0 }, passed: true)
    lambda do |run, env:, argv:|
      calls << { run:, env:, argv: }
      next true unless argv.first == "rspec"

      report = argv[argv.index("--out") + 1]
      File.write(report, JSON.generate(examples: [], summary:))
      passed
    end
  end

  let(:everything_exists) { ->(_app, _path) { true } }

  it "names one row per section 13 criterion, AC1 to AC7, in order" do
    expect(described_class::ROWS.map(&:id)).to eq(%w[AC1 AC2 AC3 AC4 AC5 AC6 AC7])
  end

  # "bin/timekeeping-demo proof restarts Timekeeping alone and then the monolith alone with work in flight"
  # "The 12.3 contract suite is green with nothing skipped after each restart"
  it "AC4 restarts Timekeeping, runs both contract suites, restarts the monolith, then runs both contract suites again" do
    ac4 = described_class::ROWS.find { |row| row.id == "AC4" }
    contracts = [[:monolith, ["spec/contracts/timekeeping"], nil], [:timekeeping, ["spec/contracts"], nil]]

    expect(ac4.runs.map { |run| [run.app, run.paths, run.tag] }).to eq([
      [:monolith, [described_class::RESTART_SPEC], "restarts:timekeeping"],
      *contracts,
      [:monolith, [described_class::RESTART_SPEC], "restarts:monolith"],
      *contracts
    ])
  end

  it "runs every row's specs live, removing any owner state or regression flag, with a ledger of its own per run" do
    calls = []
    out = StringIO.new

    status = described_class.run(runner: fake_runner(calls), exists: everything_exists, out:)

    expect(status).to eq(described_class::EX_OK)
    specs = calls.select { |call| call[:argv].first == "rspec" }
    expect(specs.size).to eq(described_class::ROWS.sum { |row| row.runs.size })
    specs.each do |call|
      expect(call[:env]).to include("TIMEKEEPING_LIVE" => "1", "TIMEKEEPING_REGRESSION" => nil, "TIMEKEEPING_OWNER_STATE" => nil)
      expect(call[:argv]).to start_with("rspec", *call[:run].paths)
      expect(call[:argv]).to include("--format", "json", "progress")
    end
    expect(specs.map { |call| call[:env].fetch("TIMEKEEPING_QUEUE_LEDGER_PATH") }.uniq.size).to eq(specs.size)
    expect(out.string.lines.map { |line| line[/\AAC\d/] }).to eq(%w[AC1 AC2 AC3 AC4 AC5 AC6 AC7])
    expect(out.string.lines).to all(end_with("green\n"))
  end

  it "passes the restart runs' tag filter to rspec" do
    calls = []
    described_class.run(runner: fake_runner(calls), exists: everything_exists, out: StringIO.new)

    tagged = calls.select { |call| call[:run].tag }
    expect(tagged.map { |call| call[:argv].each_cons(2).find { |flag, _| flag == "--tag" }&.last })
      .to eq(%w[restarts:timekeeping restarts:monolith])
  end

  # "bin/timekeeping-demo proof exits 0 only when every section 13 row is green"
  {
    "a skipped or pending example" => [{ example_count: 2, failure_count: 0, pending_count: 1 }, true, "1 pending or skipped"],
    "a failed example" => [{ example_count: 2, failure_count: 1, pending_count: 0 }, false, "1 failed"],
    "no example at all" => [{ example_count: 0, failure_count: 0, pending_count: 0 }, true, "ran no example"],
    "an error outside an example" => [{ example_count: 2, failure_count: 0, pending_count: 0,
                                         errors_outside_of_examples_count: 1 }, false, "1 errors outside examples"],
    "a non-zero exit with a clean report" => [{ example_count: 2, failure_count: 0, pending_count: 0 }, false,
                                              "rspec exited non-zero"]
  }.each do |name, (summary, passed, reason)|
    it "fails a row whose run shows #{name}, names the reason, and still runs every other row" do
      calls = []
      clean = fake_runner(calls)
      red = fake_runner(calls, summary:, passed:)
      runner = ->(run, env:, argv:) { (run.label == "money guard" ? red : clean).call(run, env:, argv:) }
      out = StringIO.new

      status = described_class.run(runner:, exists: everything_exists, out:)

      expect(status).to eq(described_class::EX_FAILURE)
      expect(out.string).to include("AC2 financial parity by snapshot: RED (money guard: #{reason})")
      expect(out.string.lines.size).to eq(described_class::ROWS.size)
      expect(calls.count { |call| call[:argv].first == "rspec" }).to eq(described_class::ROWS.sum { |row| row.runs.size })
    end
  end

  it "loads Timekeeping's schema before each Timekeeping contract run, in its bundle, and fails the run without rspec when that fails" do
    calls = []
    runner = lambda do |run, env:, argv:|
      calls << [run.label, argv.first(2)]
      argv.first == "rspec" ? fake_runner([]).call(run, env:, argv:) : false
    end
    out = StringIO.new

    status = described_class.run(runner:, exists: everything_exists, out:)

    expect(status).to eq(described_class::EX_FAILURE)
    tk = calls.select { |label, _| label == "Timekeeping contract suite" }
    expect(tk.map(&:last).uniq).to eq([%w[rails db:schema:load]])
    expect(out.string).to include("Timekeeping contract suite: rails db:schema:load failed")
    expect(out.string).to match(/^AC1 .*green$/)
  end

  it "fails a row whose run wrote no report, or an unreadable one" do
    out = StringIO.new
    runner = ->(_run, env:, argv:) { true } # rubocop:disable Lint/UnusedBlockArgument

    status = described_class.run(runner:, exists: everything_exists, out:)

    expect(status).to eq(described_class::EX_FAILURE)
    expect(out.string.lines).to all(match(/RED \(.*no report at /))
  end

  it "reads a UTF-8 report while the default external encoding is US-ASCII" do
    Dir.mktmpdir do |dir|
      path = File.join(dir, "report.json")
      File.write(path, JSON.generate(examples: [{ full_description: "keeps the owner\u2019s entries" }],
                                     summary: { example_count: 1, failure_count: 0, pending_count: 0 }))
      previous = Encoding.default_external
      begin
        Encoding.default_external = Encoding::US_ASCII
        expect(described_class.read_summary(path)).to include(example_count: 1)
      ensure
        Encoding.default_external = previous
      end
    end
  end

  it "fails AC1 without starting rspec when the journey spec is missing, instead of running an empty directory" do
    calls = []
    out = StringIO.new
    exists = ->(_app, path) { path != "spec/e2e/timekeeping/journey_spec.rb" }

    status = described_class.run(runner: fake_runner(calls), exists:, out:)

    expect(status).to eq(described_class::EX_FAILURE)
    expect(out.string).to include("AC1 end-to-end journey on both tenants: RED (journey and section 12.5 cases: " \
                                  "missing spec/e2e/timekeeping/journey_spec.rb)")
    expect(calls.map { |call| call[:run].label }).not_to include("journey and section 12.5 cases")
  end

  it "names a spec file for every row that exists in this checkout, except the AC1 journey that #26 adds" do
    described_class::ROWS.flat_map(&:runs).each do |run|
      next if run.required == "spec/e2e/timekeeping/journey_spec.rb"

      directory = TimekeepingDemo::CLI.application_directory(Rails.root.to_s, run.app)
      expect(File).to exist(File.join(directory, run.required)), "#{run.label}: #{run.required}"
    end
  end

  context "more tests 2" do
    it "find_row answers the AC4 row by its exact id and nil for an unknown, lower-case or empty id" do
      ac4 = described_class::ROWS.find { |row| row.id == "AC4" }

      expect(described_class.find_row("AC4")).to eq(ac4)
      expect(described_class.find_row("AC9")).to be_nil
      expect(described_class.find_row("ac4")).to be_nil
      expect(described_class.find_row("")).to be_nil
    end
  end
end
