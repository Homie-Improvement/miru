# frozen_string_literal: true

require "rails_helper"
require "json"
require "open3"
require "openssl"
require "stringio"
require "tmpdir"

# `up` builds each application's image through ImageBuilder unless it is given
# one. Examples that do not exercise the image build answer one fixed image ID
# instead of running docker.
RSpec.shared_context "with a fixed image ID for every cli_spec up launch" do
  before do
    fixed_builder = instance_double(TimekeepingDemo::ImageBuilder, build: "sha256:#{'d' * 64}")
    allow(TimekeepingDemo::ImageBuilder).to receive(:new).and_return(fixed_builder)
  end
end

RSpec.describe TimekeepingDemo::CLI do
  include_context "with a fixed image ID for every cli_spec up launch"

  it "writes a versions file that holds no generated credential" do
    started = []
    supervisor = instance_double(TimekeepingDemo::Supervisor)
    allow(supervisor).to receive(:prepare) { |*_args, **_kwargs| true }
    allow(supervisor).to receive(:run) do |specs, *_rest, **_kwargs|
      started.concat(specs)
      0
    end

    Dir.mktmpdir do |state_dir|
      env = {
        "DB_USER" => "monolith_user",
        "TIMEKEEPING_DATABASE_URL" => "postgres://timekeeping_user:tk_db_secret@127.0.0.1:5432/timekeeping_development"
      }
      original = env.keys.index_with { |key| ENV.fetch(key, nil) }
      begin
        env.each { |key, value| ENV[key] = value }
        described_class.run(["up"], root: Rails.root.to_s, supervisor:, state_dir:)
      ensure
        original.each { |key, value| ENV[key] = value }
      end

      # "`bin/timekeeping-demo up` starts the runtime and records each application's version or artifact digest to a file."
      versions_text = File.read(File.join(state_dir, "versions.json"))
      versions = JSON.parse(versions_text)
      expect(versions).to include("monolith", "timekeeping")

      # "No credential is written to a checked-in file."
      expect(versions_text).not_to include("PRIVATE KEY")
      expect(versions_text).not_to include("tk_db_secret")
      secrets = started.flat_map { |spec| spec.env.values_at(*%w[TIMEKEEPING_SERVICE_TOKEN TIMEKEEPING_TOKEN_PRIVATE_KEY]) }.compact
      expect(secrets).not_to be_empty
      secrets.reject(&:empty?).each { |secret| expect(versions_text).not_to include(secret) }
    end
  end

  it "up writes versions.json for both applications, replaces it on a second run, and keeps credentials out of it" do
    governed_keys = %w[TIMEKEEPING_DATABASE_URL DATABASE_URL DB_USER DB_PASS]
    saved = governed_keys.index_with { |key| ENV.fetch(key, nil) }
    root = Rails.root.to_s
    head, status = Open3.capture2("git", "-C", root, "rev-parse", "HEAD")
    skip "the checkout is not a git work tree" unless status.success?

    begin
      # Different database users on each side, so the launcher's shared-credential refusal does not apply.
      ENV["TIMEKEEPING_DATABASE_URL"] = "postgres://timekeeping_demo_user@127.0.0.1:5432/timekeeping_demo"
      ENV["DATABASE_URL"] = "postgres://monolith_demo_user@127.0.0.1:5432/miru_demo"
      ENV.delete("DB_USER")
      ENV.delete("DB_PASS")

      Dir.mktmpdir("timekeeping-demo-state") do |state_dir|
        versions_path = File.join(state_dir, "versions.json")

        # "`bin/timekeeping-demo up` starts the runtime and records each application's version or artifact digest to a file."
        expect(described_class.run(["up"], root:, supervisor: spy("supervisor"), state_dir:)).to eq(0)
        first_text = File.read(versions_path)
        first = JSON.parse(first_text)
        expect(first.dig("monolith", "revision")).to eq(head.strip)
        expect(first.dig("timekeeping", "revision")).to eq(head.strip)
        expect(first.dig("timekeeping", "tree")).to match(/\A\h{40}\z/)

        # A second run replaces the record rather than appending to it, so the file stays one JSON document.
        expect(described_class.run(["up"], root:, supervisor: spy("supervisor"), state_dir:)).to eq(0)
        second_text = File.read(versions_path)
        expect { JSON.parse(second_text) }.not_to raise_error
        expect(JSON.parse(second_text).keys).to include("monolith", "timekeeping")

        # "No credential is written to a checked-in file."
        [first_text, second_text].each do |text|
          expect(text).not_to include("PRIVATE KEY")
          expect(text).not_to include("PUBLIC KEY")
          expect(text).not_to include("timekeeping_demo_user")
          expect(text).not_to include("monolith_demo_user")
          expect(text).not_to match(/TOKEN|_KEY|_URL/)
        end
      end
    ensure
      saved.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
    end
  end

  it "exits 64 for an unknown verb and starts nothing" do
    # A double with no allowed messages fails the example if the CLI asks it to start anything.
    supervisor = double("timekeeping demo supervisor")

    Dir.mktmpdir("timekeeping-demo-state") do |state_dir|
      status = nil
      expect do
        status = described_class.run(["bogus"], root: Rails.root.to_s, supervisor:, state_dir:)
      end.to output.to_stdout_from_any_process.or(output.to_stderr_from_any_process)

      expect(status).to eq(64)
      expect(Dir.children(state_dir)).to be_empty
    end
  end
end

RSpec.describe TimekeepingDemo::CLI, "up with a recording supervisor" do
  include_context "with a fixed image ID for every cli_spec up launch"

  # Records every call the CLI makes, so no process is started.
  let(:recording_supervisor_class) do
    Class.new do
      attr_reader :specs

      def initialize
        @specs = []
      end

      def method_missing(_name, *args, **_kwargs, &)
        args.flatten.each { |arg| @specs << arg if arg.is_a?(TimekeepingDemo::ProcessSpec) }
        0
      end

      def respond_to_missing?(*)
        true
      end
    end
  end

  it "up hands the supervisor only the two web apps, both relay workers and the invoice-operation worker, and writes versions.json" do
    saved = ENV.to_h.slice("TIMEKEEPING_DATABASE_URL", "DB_USER", "DATABASE_URL")
    supervisor = recording_supervisor_class.new
    Dir.mktmpdir("timekeeping-demo-state") do |state_dir|
      ENV["TIMEKEEPING_DATABASE_URL"] = "postgres://timekeeping_demo_role@127.0.0.1/timekeeping_demo"
      ENV["DB_USER"] = "monolith_demo_role"
      ENV.delete("DATABASE_URL")

      status = described_class.run(["up"], root: Rails.root.to_s, supervisor:, state_dir:)

      expect(status).to eq(0)
      # "The runtime therefore starts the monolith web app, the Timekeeping web app, the Timekeeping relay worker,
      # the monolith relay worker and the invoice-operation worker, and nothing else."
      # Each application's database is prepared in a container of its own before these start.
      prepare_names = %w[monolith_prepare timekeeping_prepare]
      expect(supervisor.specs.map(&:name)).to include(*prepare_names)
      names = supervisor.specs.map(&:name).uniq - prepare_names
      expect(names).to contain_exactly("monolith_web", "monolith_relay", "monolith_invoice_operations",
                                       "timekeeping_web", "timekeeping_relay")
      expect(supervisor.specs.flat_map(&:argv)).not_to include("config/solid_queue.yml")

      # "`bin/timekeeping-demo up` starts the runtime and records each application's version or artifact digest to a file."
      versions = JSON.parse(File.read(File.join(state_dir, "versions.json")))
      %w[monolith timekeeping].each do |app|
        expect(versions.fetch(app).fetch("revision")).to match(/\A\h{40}\z/)
      end
    end
  ensure
    %w[TIMEKEEPING_DATABASE_URL DB_USER DATABASE_URL].each { |key| ENV.delete(key) }
    saved&.each { |key, value| ENV[key] = value }
  end
end

RSpec.describe TimekeepingDemo::CLI, "up with caller-supplied credentials" do
  include_context "with a fixed image ID for every cli_spec up launch"

  # Starts nothing: collects the process specs the CLI hands the supervisor.
  # prepare spawns real children with each spec's env, so its specs are a
  # credential boundary too and are recorded beside the run specs.
  def caller_credentials_recording_supervisor(started, prepared)
    supervisor = instance_double(TimekeepingDemo::Supervisor)
    allow(supervisor).to receive(:prepare) { |specs, **| prepared.concat(specs) }
    allow(supervisor).to receive(:run) { |specs, **| started.concat(specs) }
    supervisor
  end

  # True when every prepare container gets exactly the environment its
  # application's process containers get: one per application, never mixed.
  def caller_credentials_prepare_env_matches?(prepared, started)
    prepared.map(&:app).sort == started.map(&:app).uniq.sort &&
      prepared.all? { |prepare| started.select { |spec| spec.app == prepare.app }.all? { |spec| spec.env == prepare.env } }
  end

  it "up with all three caller credentials gives each app exactly its permitted values and writes none of them out" do
    supplied = TimekeepingDemo::Credentials.generate
    keys = TimekeepingDemo::Credentials::ENV_KEYS
    private_key = keys.fetch(:private_key_pem)
    public_key = keys.fetch(:public_key_pem)
    token = keys.fetch(:service_token)
    caller_env = ENV.to_h.slice("PATH", "HOME", "GEM_HOME", "GEM_PATH").merge(
      "TIMEKEEPING_DATABASE_URL" => "postgres://timekeeping_demo_role@127.0.0.1/timekeeping_demo",
      "DB_USER" => "monolith_demo_role"
    ).merge(supplied.to_env)
    started = []
    prepared = []
    supervisor = caller_credentials_recording_supervisor(started, prepared)
    captured_out = StringIO.new
    captured_err = StringIO.new
    original_out = $stdout
    original_err = $stderr

    Dir.mktmpdir("timekeeping-demo-state") do |state_dir|
      begin
        $stdout = captured_out
        $stderr = captured_err
        status = described_class.run(["up"], root: Rails.root.to_s, supervisor:, state_dir:, caller_env:)
      ensure
        $stdout = original_out
        $stderr = original_err
      end
      expect(status).to eq(0)
      # Preparation gets exactly the checked environment of its application's run specs; a boolean, so a failure
      # prints no credential.
      expect(caller_credentials_prepare_env_matches?(prepared, started)).to be(true)

      monolith = (prepared + started).select { |spec| spec.app == :monolith }
      timekeeping = (prepared + started).select { |spec| spec.app == :timekeeping }
      expect(monolith).not_to be_empty
      expect(timekeeping).not_to be_empty

      # "`CLI.up` uses credentials from `caller_env` when all are present, and otherwise generates them as before."
      # "`CLI.up` with all three keys in caller_env gives each app exactly its permitted values, byte for byte.
      # The Timekeeping env holds no private key. Comparisons report booleans, never the values."
      monolith.each do |spec|
        expect(spec.env[private_key] == supplied.private_key_pem).to be(true)
        expect(spec.env[token] == supplied.service_token).to be(true)
        expect(spec.env.key?(public_key)).to be(false)
      end
      timekeeping.each do |spec|
        expect(spec.env[public_key] == supplied.public_key_pem).to be(true)
        expect(spec.env[token] == supplied.service_token).to be(true)
        # "Timekeeping gets the public key and the token, and never the private key."
        expect(spec.env.key?(private_key)).to be(false)
        expect(spec.env.values.any? { |value| value == supplied.private_key_pem }).to be(false)
      end

      # "Never log, print or write them to versions.json."
      # "versions.json, the captured stdout and stderr, and the runtime output hold none of the values."
      versions_text = File.read(File.join(state_dir, "versions.json"))
      secrets = supplied.to_env.values
      [versions_text, captured_out.string, captured_err.string].each do |text|
        expect(secrets.any? { |secret| text.include?(secret) }).to be(false)
      end
    end
  end

  it "up with a partial or blank caller set starts the apps with one fresh matching set and no supplied value" do
    keys = TimekeepingDemo::Credentials::ENV_KEYS
    private_key = keys.fetch(:private_key_pem)
    public_key = keys.fetch(:public_key_pem)
    token = keys.fetch(:service_token)
    supplied = TimekeepingDemo::Credentials.generate.to_env
    # The inherited environment minus the credential keys, so every other caller value is in play.
    base_env = ENV.to_h.except(*keys.values).merge(
      "DB_USER" => "monolith_user",
      "TIMEKEEPING_DATABASE_URL" => "postgres://timekeeping_user@127.0.0.1:5432/timekeeping_test"
    )
    variants = keys.values.flat_map do |key|
      [["#{key} missing", supplied.except(key)],
       ["#{key} empty", supplied.merge(key => "")],
       ["#{key} whitespace", supplied.merge(key => "  ")]]
    end

    variants.each do |label, credential_env|
      started = []
      prepared = []
      supervisor = caller_credentials_recording_supervisor(started, prepared)
      status = Dir.mktmpdir("timekeeping-demo-state") do |state_dir|
        described_class.run(["up"], root: Rails.root.to_s, supervisor:, state_dir:,
                                    caller_env: base_env.merge(credential_env))
      end

      expect(status).to eq(0), "expected status 0 with #{label}"
      expect(caller_credentials_prepare_env_matches?(prepared, started)).to be(true),
                                                                          "expected preparation to get the run env with #{label}"
      monolith = started.select { |spec| spec.app == :monolith }
      timekeeping = started.select { |spec| spec.app == :timekeeping }
      expect(monolith.empty? || timekeeping.empty?).to be(false), "expected both apps to start with #{label}"

      # "`CLI.up` uses `Credentials.from_env(caller_env) || Credentials.generate`. A partial or blank set therefore
      # gets a whole fresh set and is never mixed with supplied values."
      all_values = started.flat_map { |spec| spec.env.values }
      mixed_in = supplied.values.any? { |value| all_values.include?(value) }
      expect(mixed_in).to be(false), "expected no supplied value with #{label}"
      monolith_env = monolith.first.env
      timekeeping_env = timekeeping.first.env
      # fetch, so a token missing from both apps fails here instead of comparing nil to nil.
      shared_token = monolith_env.fetch(token) == timekeeping_env.fetch(token)
      expect(shared_token).to be(true), "expected one shared token with #{label}"
      signer = OpenSSL::PKey::RSA.new(monolith_env.fetch(private_key))
      verifier = OpenSSL::PKey::RSA.new(timekeeping_env.fetch(public_key))
      signature = signer.sign("SHA256", "timekeeping-demo")
      paired = verifier.verify("SHA256", signature, "timekeeping-demo")
      expect(paired).to be(true), "expected a matching key pair with #{label}"
      # "Timekeeping gets the public key and the token, and never the private key."
      private_key_in_timekeeping = timekeeping.any? { |spec| spec.env.key?(private_key) }
      expect(private_key_in_timekeeping).to be(false), "expected no private key in Timekeeping with #{label}"
    end
  end
end

RSpec.describe TimekeepingDemo::CLI do
  include_context "with a fixed image ID for every cli_spec up launch"

  it "up never copies a partial caller credential into any app through the toolchain, copied or always_set lists" do
    credential_keys = TimekeepingDemo::Credentials::ENV_KEYS.values
    # "Never add these keys to `TOOLCHAIN_KEYS` or to any `copied` or `always_set` list."
    # The docker client keys took the place of the toolchain keys on the container path.
    generic_lists = [TimekeepingDemo::RuntimePlan::DOCKER_CLIENT_KEYS] +
                    TimekeepingDemo::RuntimePlan::APPLICATIONS.values.flat_map { |settings| settings.values_at(:copied, :always_set) }
    expect(generic_lists.flatten.intersect?(credential_keys)).to be(false)

    supplied = TimekeepingDemo::Credentials.generate
    private_key_name = TimekeepingDemo::Credentials::ENV_KEYS.fetch(:private_key_pem)
    started = []
    supervisor = instance_double(TimekeepingDemo::Supervisor)
    allow(supervisor).to receive(:prepare)
    allow(supervisor).to receive(:run) { |specs, **_kwargs| started.concat(specs) }
    caller_env = ENV.to_h.slice(*TimekeepingDemo::RuntimePlan::DOCKER_CLIENT_KEYS).merge(
      "DB_USER" => "monolith_user",
      "TIMEKEEPING_DATABASE_URL" => "postgres://timekeeping_user@127.0.0.1:5432/timekeeping_test",
      private_key_name => supplied.private_key_pem
    )

    Dir.mktmpdir do |state_dir|
      TimekeepingDemo::CLI.run(["up"], root: Rails.root.to_s, supervisor:, state_dir:, caller_env:)
    end

    expect(started).not_to be_empty
    leaked = started.any? { |spec| spec.env.values.any? { |value| value == supplied.private_key_pem } }
    expect(leaked).to be(false)
    timekeeping_has_private_key = started.select { |spec| spec.app == :timekeeping }.any? { |spec| spec.env.key?(private_key_name) }
    expect(timekeeping_has_private_key).to be(false)
  end
end

RSpec.describe TimekeepingDemo::CLI do
  include_context "with a fixed image ID for every cli_spec up launch"

  it "run without a supervisor builds one that records containers in tmp/timekeeping-demo/containers" do
    root = Rails.root.to_s
    built_with = []
    supervisor = instance_double(TimekeepingDemo::Supervisor)
    # Stops `up` at prepare, so no process starts and no versions file is written.
    allow(supervisor).to receive(:prepare).and_raise(TimekeepingDemo::Supervisor::ProcessFailed, "stopped by the test")
    allow(TimekeepingDemo::Supervisor).to receive(:new) do |**kwargs|
      built_with << kwargs
      supervisor
    end
    caller_env = {
      "PATH" => ENV.fetch("PATH", ""),
      "DB_USER" => "cli_groups_monolith_user",
      "TIMEKEEPING_DATABASE_URL" => "postgres://cli_groups_timekeeping_user@127.0.0.1:5432/timekeeping_cli_groups_test"
    }

    status = nil
    expect { status = described_class.run(["up"], root:, caller_env:) }.to output.to_stderr

    # "a containers file that replaces the process groups file"
    expect(built_with.size).to eq(1)
    expect(built_with.first[:containers_path]).to eq(File.join(root, "tmp", "timekeeping-demo", "containers"))
    expect(status).to eq(described_class::EX_FAILURE)
  end

  it "up gives the default image builder and supervisor the Docker client settings from caller_env, not its own" do
    root = Rails.root.to_s
    docker_env = { "PATH" => ENV.fetch("PATH", ""), "DOCKER_HOST" => "unix:///selected.sock" }
    caller_env = docker_env.merge(
      "DB_USER" => "cli_docker_env_monolith_user",
      "TIMEKEEPING_DATABASE_URL" => "postgres://cli_docker_env_timekeeping_user@127.0.0.1:5432/timekeeping_cli_docker_test"
    )
    supervisor = instance_double(TimekeepingDemo::Supervisor)
    allow(supervisor).to receive(:prepare).and_raise(TimekeepingDemo::Supervisor::ProcessFailed, "stopped by the test")
    docker_client = ->(*) { true }
    allow(TimekeepingDemo::Supervisor).to receive(:docker_client).and_return(docker_client)
    allow(TimekeepingDemo::Supervisor).to receive(:new).and_return(supervisor)

    Dir.mktmpdir("cli-docker-env") do |state_dir|
      expect { described_class.run(["up"], root:, state_dir:, caller_env:) }.to output.to_stderr
    end

    expect(TimekeepingDemo::ImageBuilder).to have_received(:new).with(root:, docker_env:)
    expect(TimekeepingDemo::Supervisor).to have_received(:docker_client).with(docker_env)
    expect(TimekeepingDemo::Supervisor).to have_received(:new).with(hash_including(docker: docker_client))
  end
end

RSpec.describe TimekeepingDemo::CLI do
  include_context "with a fixed image ID for every cli_spec up launch"

  # "Hold them as `TimekeepingDemo::Credentials::ENV_KEYS` and make lib/timekeeping_demo/runtime_plan.rb refer to that constant."
  # Renaming the keys in that one constant must rename them in every app's environment.
  it "up hands each app its credential entries under the key names Credentials::ENV_KEYS holds" do
    renamed_keys = { private_key_pem: "DEMO_RENAMED_PRIVATE", public_key_pem: "DEMO_RENAMED_PUBLIC",
                     service_token: "DEMO_RENAMED_TOKEN" }.freeze
    stub_const("TimekeepingDemo::Credentials::ENV_KEYS", renamed_keys)
    supplied = TimekeepingDemo::Credentials.generate
    caller_env = {
      "PATH" => ENV.fetch("PATH", "/usr/bin"),
      "DB_USER" => "monolith_user",
      "TIMEKEEPING_DATABASE_URL" => "postgres://timekeeping_demo_user@127.0.0.1:5432/timekeeping_demo_test",
      renamed_keys[:private_key_pem] => supplied.private_key_pem,
      renamed_keys[:public_key_pem] => supplied.public_key_pem,
      renamed_keys[:service_token] => supplied.service_token
    }
    started = []
    supervisor = instance_double(TimekeepingDemo::Supervisor)
    allow(supervisor).to receive(:prepare)
    allow(supervisor).to receive(:run) { |specs, **| started.concat(specs) }

    Dir.mktmpdir do |state_dir|
      described_class.run(["up"], root: Rails.root.to_s, supervisor:, state_dir:, caller_env:)
    end

    monolith = started.select { |spec| spec.app == :monolith }
    timekeeping = started.select { |spec| spec.app == :timekeeping }
    expect(monolith).not_to be_empty
    expect(timekeeping).not_to be_empty
    expect(monolith.all? { |spec| spec.env[renamed_keys[:private_key_pem]] == supplied.private_key_pem }).to be(true)
    expect(monolith.all? { |spec| spec.env[renamed_keys[:service_token]] == supplied.service_token }).to be(true)
    expect(timekeeping.all? { |spec| spec.env[renamed_keys[:public_key_pem]] == supplied.public_key_pem }).to be(true)
    expect(timekeeping.all? { |spec| spec.env[renamed_keys[:service_token]] == supplied.service_token }).to be(true)
    expect(timekeeping.none? { |spec| spec.env.key?(renamed_keys[:private_key_pem]) }).to be(true)
    old_names = %w[TIMEKEEPING_TOKEN_PRIVATE_KEY TIMEKEEPING_TOKEN_PUBLIC_KEY TIMEKEEPING_SERVICE_TOKEN]
    expect(started.none? { |spec| old_names.any? { |name| spec.env.key?(name) } }).to be(true)
  end
end

RSpec.describe TimekeepingDemo::CLI do
  it "default regression runner hands argv to system as separate arguments and never as a shell string" do
    root = Dir.mktmpdir("regression root with space")
    calls = []
    allow(described_class).to receive(:system) do |*args, **opts|
      calls << [args, opts]
      false
    end

    runner = described_class.default_regression_runner(root:, caller_env: { "KEEP_ME" => "1" })
    hostile = "spec/x_spec.rb; touch #{root}/pwned"
    result = runner.call(env: { "TIMEKEEPING_OWNER_STATE" => "legacy" }, argv: [hostile, "--tag", "~switches_owner"])

    # "The default runner, built by `CLI.run` from `root:` and `caller_env:`, uses `system(env, "bundle", "exec", "rspec", *argv, chdir: root)` with an argv array, never a shell string."
    expect(calls.size).to eq(1)
    args, opts = calls.first
    expect(args).to eq([{ "KEEP_ME" => "1", "DATABASE_URL" => "", "RAILS_ENV" => "test",
                          "TIMEKEEPING_OWNER_STATE" => "legacy" },
                        "bundle", "exec", "rspec", hostile, "--tag", "~switches_owner"])
    expect(opts).to eq(chdir: root)
    expect(result).to be(false)
    expect(File).not_to exist(File.join(root, "pwned"))
  ensure
    FileUtils.rm_rf(root) if root
  end
end

RSpec.describe TimekeepingDemo::CLI do
  it "regression children never inherit the caller's owner state or queue ledger path" do
    envs = []
    allow(described_class).to receive(:system) do |env, *_args, **_opts|
      envs << env
      true
    end
    supervisor = double("timekeeping demo supervisor")
    parent_ledger = "/parent/queue_ledger.json"
    caller_env = { "TIMEKEEPING_OWNER_STATE" => "rollback", "TIMEKEEPING_QUEUE_LEDGER_PATH" => parent_ledger }

    Dir.mktmpdir do |dir|
      state_dir = File.join(dir, "state")
      expect do
        described_class.run(["regression"], root: Rails.root.to_s, supervisor:, state_dir:, caller_env:)
      end.to output.to_stdout

      expect(Dir).not_to exist(state_dir)
    end

    # "Each child env sets `TIMEKEEPING_OWNER_STATE` to its state (overriding any caller value), `TIMEKEEPING_REGRESSION=1`, `TIMEKEEPING_LIVE=1`, and its own `TIMEKEEPING_QUEUE_LEDGER_PATH` in a fresh temp directory (a child rspec that inherits the parent's ledger path deletes the parent's ledger at suite start)."
    state_envs = envs.reject { |env| env["TIMEKEEPING_OWNER_STATE"] == "" }
    expect(state_envs.pluck("TIMEKEEPING_OWNER_STATE")).to eq(%w[legacy timekeeping rollback])
    ledgers = envs.pluck("TIMEKEEPING_QUEUE_LEDGER_PATH")
    expect(ledgers).to all(be_a(String))
    expect(ledgers).not_to include(parent_ledger)
    expect(ledgers.uniq.size).to eq(envs.size)

    # The report pass runs with "no owner state": an empty value overrides the
    # inherited key and, unlike a removed key, cannot be filled by dotenv.
    report_envs = envs - state_envs
    expect(report_envs.size).to eq(1)
    expect(report_envs.first).to have_key("TIMEKEEPING_OWNER_STATE")
    expect(report_envs.first["TIMEKEEPING_OWNER_STATE"]).to eq("")
  end
end

RSpec.describe TimekeepingDemo::CLI do
  it "an unknown verb or a regression verb with extra arguments returns 64 and starts neither the supervisor nor the runner" do
    supervisor = double("timekeeping demo supervisor")
    regression_runner = double("regression runner")

    [["nope"], ["regression", "; rm -rf /"]].each do |argv|
      Dir.mktmpdir do |dir|
        state_dir = File.join(dir, "state")
        status = nil
        # "`CLI.run(["nope"])` returns 64 and calls neither the supervisor nor the runner"
        expect do
          status = described_class.run(argv, root: Rails.root.to_s, supervisor:, state_dir:, regression_runner:)
        end.to output(/regression/).to_stderr

        expect(status).to eq(described_class::EX_USAGE)
        expect(status).to eq(64)
        expect(Dir).not_to exist(state_dir)
      end
    end
  end
end

RSpec.describe TimekeepingDemo::CLI do
  it "regression calls the runner once per state, in order, with the full 12.1 list and never builds the supervisor" do
    # The literal 12.1 list, characterization specs included, is pinned in regression_spec.rb.
    expected_specs = TimekeepingDemo::Regression::SPECS
    flags = ["--tag", "~switches_owner"]
    calls = []
    runner = lambda do |env:, argv:|
      calls << { env:, argv: }
      # The report pass must leave a readable json report for the run to pass.
      File.write(argv[argv.index("--out") + 1], JSON.generate("examples" => [])) if argv.include?("switches_owner")
      true
    end
    supervisor = double("timekeeping demo supervisor")

    Dir.mktmpdir do |parent|
      state_dir = File.join(parent, "state")
      status = nil
      expect do
        status = described_class.run(["regression"], root: Rails.root.to_s, supervisor:, state_dir:,
                                                     caller_env: {}, regression_runner: runner)
      end.to output.to_stdout

      expect(status).to eq(0)
      # "`CLI.run([\"regression\"])` never calls the supervisor."
      expect(File).not_to exist(state_dir)
    end

    state_calls = calls.select { |call| call[:argv].include?("~switches_owner") }
    # "`CLI.run([\"regression\"])` calls the runner three times with each state (legacy, timekeeping, rollback) and the full list, including the three characterization specs"
    expect(state_calls.map { |call| call[:env]["TIMEKEEPING_OWNER_STATE"] }).to eq(%w[legacy timekeeping rollback])
    state_calls.each do |call|
      expect(call[:argv] - flags).to contain_exactly(*expected_specs)
      expect(call[:argv]).to include(*flags)
      expect(call[:argv][call[:argv].index("--tag") + 1]).to eq("~switches_owner")
    end
  end
end

RSpec.describe TimekeepingDemo::CLI do
  it "USAGE names both the up and the regression commands" do
    # "USAGE names up and regression, and `CLI.run([\"nope\"])` still returns `EX_USAGE` and starts nothing"
    expect(described_class::USAGE).to match(/\bup\b/)
    expect(described_class::USAGE).to match(/\bregression\b/)
  end
end

RSpec.describe TimekeepingDemo::CLI do
  it "the default regression runner calls system with an argv array, the child state over the caller's, chdir root, and passes nil through" do
    caller_env = { "TIMEKEEPING_OWNER_STATE" => "rollback", "KEEP_ME" => "x" }
    # "The default runner, built by `CLI.run` from `root:` and `caller_env:`, uses `system(env, \"bundle\", \"exec\", \"rspec\", *argv, chdir: root)` with an argv array, never a shell string."
    expect(described_class).to receive(:system)
      .with({ "TIMEKEEPING_OWNER_STATE" => "legacy", "KEEP_ME" => "x", "DATABASE_URL" => "", "RAILS_ENV" => "test" },
            "bundle", "exec", "rspec", "spec/a b_spec.rb", "--tag", "~switches_owner", chdir: "/srv/app")
      .and_return(nil)

    runner = described_class.default_regression_runner(root: "/srv/app", caller_env:)
    result = runner.call(env: { "TIMEKEEPING_OWNER_STATE" => "legacy" },
                         argv: ["spec/a b_spec.rb", "--tag", "~switches_owner"])

    # "Only `true` counts as a pass; `false` and `nil` (spawn failure, killed by a signal) fail."
    expect(result).to be_nil
    expect(caller_env).to eq("TIMEKEEPING_OWNER_STATE" => "rollback", "KEEP_ME" => "x")
  end
end

RSpec.describe TimekeepingDemo::CLI do
  # "Each child env sets `TIMEKEEPING_OWNER_STATE` to its state (overriding any caller value), `TIMEKEEPING_REGRESSION=1`,
  # `TIMEKEEPING_LIVE=1`, and its own `TIMEKEEPING_QUEUE_LEDGER_PATH` in a fresh temp directory (a child rspec that
  # inherits the parent's ledger path deletes the parent's ledger at suite start)."
  it "regression overrides a caller TIMEKEEPING_OWNER_STATE per state and sends no owner state to the report pass" do
    calls = []
    runner = ->(env:, argv:) { calls << [env, argv] and true }

    Dir.mktmpdir do |state_dir|
      caller_env = { "TIMEKEEPING_OWNER_STATE" => "rollback", "TIMEKEEPING_QUEUE_LEDGER_PATH" => "/caller/ledger.json" }
      expect do
        described_class.run(["regression"], root: Rails.root.to_s, supervisor: double("timekeeping demo supervisor"),
                                            state_dir:, caller_env:, regression_runner: runner)
      end.to output.to_stdout

      state_calls = calls.reject { |_env, argv| argv.include?("switches_owner") }
      report_calls = calls.select { |_env, argv| argv.include?("switches_owner") }
      expect(state_calls.map { |env, _argv| env["TIMEKEEPING_OWNER_STATE"] }).to eq(%w[legacy timekeeping rollback])
      expect(report_calls.size).to eq(1)
      # The child env is merged over the caller's, so the report pass must set the key to "", not omit it: an
      # omitted key would inherit the caller's state, and a removed one could be filled by dotenv.
      report_env = caller_env.merge(report_calls.first.first)
      expect(report_env["TIMEKEEPING_OWNER_STATE"]).to eq("")
      expect(calls.map { |env, _argv| env["TIMEKEEPING_QUEUE_LEDGER_PATH"] }).not_to include("/caller/ledger.json")
      expect(Dir.children(state_dir)).to be_empty
    end
  end
end

RSpec.describe TimekeepingDemo::CLI, "regression database guard" do
  def run_regression_with(database_url)
    status = nil
    expect do
      status = described_class.run(["regression"], root: Rails.root.to_s,
                                                   caller_env: { "DATABASE_URL" => database_url })
    end.to output(/timekeeping-demo: DATABASE_URL/).to_stderr
    status
  end

  it "refuses a caller DATABASE_URL that any reader would open as a non-test database before running anything" do
    expect(described_class).not_to receive(:system)

    [
      "postgresql://user@127.0.0.1/miru_web_development",
      "postgresql://user@127.0.0.1/miru_web_test?dbname=miru_web_development",
      "postgresql://user@127.0.0.1/miru_web_test?database=miru_web_development",
      "not a url"
    ].each do |url|
      expect(run_regression_with(url)).to eq(described_class::EX_CONFIG)
    end
  end

  it "passes a _test DATABASE_URL through and sets an absent one to empty so dotenv cannot fill it" do
    envs = []
    allow(described_class).to receive(:system) do |env, *_args, **_opts|
      envs << env
      true
    end

    test_url = "postgresql://user@127.0.0.1/miru_web_test"
    expect do
      described_class.run(["regression"], root: Rails.root.to_s, caller_env: { "DATABASE_URL" => test_url })
    end.to output.to_stdout
    expect(envs.pluck("DATABASE_URL").uniq).to eq([test_url])

    envs.clear
    expect { described_class.run(["regression"], root: Rails.root.to_s, caller_env: {}) }.to output.to_stdout
    expect(envs.pluck("DATABASE_URL").uniq).to eq([""])
  end

  # With no URL, config/database.yml picks the database by Rails environment;
  # development would select miru_web_development.
  it "runs every child in the test Rails environment when the caller has no URL and selects development" do
    envs = []
    allow(described_class).to receive(:system) do |env, *_args, **_opts|
      envs << env
      true
    end

    [{ "RAILS_ENV" => "development" }, { "RAILS_ENV" => "development", "DATABASE_URL" => "" }].each do |caller_env|
      envs.clear
      expect { described_class.run(["regression"], root: Rails.root.to_s, caller_env:) }.to output.to_stdout
      expect(envs.size).to eq(4)
      expect(envs.pluck("RAILS_ENV").uniq).to eq(["test"])
      expect(envs.pluck("DATABASE_URL").uniq).to eq([""])
    end
  end
end

RSpec.describe TimekeepingDemo::CLI, "up with one application" do
  include_context "with a fixed image ID for every cli_spec up launch"

  let(:recording_supervisor) do
    Class.new do
      attr_reader :prepared, :started

      def prepare(specs, stop_signals:) = (@prepared = specs) && stop_signals
      def run(specs, stop_signals:) = (@started = specs) && stop_signals && 0
    end.new
  end

  def with_demo_env
    saved = ENV.to_h.slice("TIMEKEEPING_DATABASE_URL", "DB_USER", "DATABASE_URL")
    ENV["TIMEKEEPING_DATABASE_URL"] = "postgres://timekeeping_demo_role@127.0.0.1/timekeeping_demo"
    ENV["DB_USER"] = "monolith_demo_role"
    ENV.delete("DATABASE_URL")
    yield
  ensure
    %w[TIMEKEEPING_DATABASE_URL DB_USER DATABASE_URL].each { |key| ENV.delete(key) }
    saved&.each { |key, value| ENV[key] = value }
  end

  # "Rebuild and restart Timekeeping while the monolith stays at its prior artifact, then the monolith while Timekeeping stays unchanged; versions recorded"
  {
    "monolith" => %w[monolith_web monolith_relay monolith_invoice_operations],
    "timekeeping" => %w[timekeeping_web timekeeping_relay]
  }.each do |app, names|
    it "up #{app} prepares and starts only #{app}'s processes and records only its version in versions-#{app}.json" do
      supervisor = recording_supervisor
      Dir.mktmpdir("timekeeping-demo-state") do |state_dir|
        status = with_demo_env { described_class.run(["up", app], root: Rails.root.to_s, supervisor:, state_dir:) }

        expect(status).to eq(0)
        expect(supervisor.prepared.map(&:name)).to eq(["#{app}_prepare"])
        expect(supervisor.started.map(&:name)).to match_array(names)
        versions = JSON.parse(File.read(File.join(state_dir, "versions-#{app}.json")))
        expect(versions.keys).to eq([app])
        expect(versions.fetch(app).fetch("revision")).to match(/\A\h{40}\z/)
        expect(File).not_to exist(File.join(state_dir, "versions.json"))
      end
    end
  end

  it "up with an unknown application, or more than one, answers 64 and starts nothing" do
    [%w[up web], %w[up monolith timekeeping]].each do |argv|
      Dir.mktmpdir do |dir|
        state_dir = File.join(dir, "state")
        status = nil
        expect { status = described_class.run(argv, root: Rails.root.to_s, supervisor: double("supervisor"), state_dir:) }
          .to output(/proof/).to_stderr
        expect(status).to eq(described_class::EX_USAGE)
        expect(Dir).not_to exist(state_dir)
      end
    end
  end
end

RSpec.describe TimekeepingDemo::CLI, "proof" do
  it "proof hands every row to the given runner and never builds a supervisor" do
    calls = []
    runner = lambda do |run, env:, argv:|
      next true unless argv.first == "rspec"

      calls << run
      File.write(argv[argv.index("--out") + 1],
                 JSON.generate(summary: { example_count: 1, failure_count: 0, pending_count: 0 }))
      env && true
    end
    Dir.mktmpdir do |dir|
      state_dir = File.join(dir, "state")
      status = nil
      expect do
        status = described_class.run(["proof"], root: Rails.root.to_s, supervisor: double("supervisor"), state_dir:,
                                                proof_runner: runner)
      end.to output(/AC7/).to_stdout

      # AC1's journey spec may not exist in this checkout yet; every other row runs.
      expect(calls.size).to be >= TimekeepingDemo::Proof::ROWS.sum { |row| row.runs.size } - 1
      expect([0, 1]).to include(status)
      expect(Dir).not_to exist(state_dir)
    end
  end

  it "the default proof runner refuses a database URL that is not a _test database, or no Timekeeping URL" do
    good_tk = "postgres://tk@127.0.0.1/timekeeping_test"
    [
      [{ "DATABASE_URL" => "postgres://root@127.0.0.1/miru_web_development", "TIMEKEEPING_DATABASE_URL" => good_tk }, /DATABASE_URL names/],
      [{ "DATABASE_URL" => "", "TIMEKEEPING_DATABASE_URL" => "postgres://tk@127.0.0.1/timekeeping" }, /TIMEKEEPING_DATABASE_URL names/],
      [{ "DATABASE_URL" => "" }, /TIMEKEEPING_DATABASE_URL must name/]
    ].each do |caller_env, message|
      expect { described_class.default_proof_runner(root: Rails.root.to_s, caller_env:) }
        .to raise_error(TimekeepingDemo::ConfigurationError, message)
    end
  end

  it "the default proof runner runs each application's specs from its own directory and bundle, the child's env winning" do
    root = "/srv/app"
    caller_env = { "DATABASE_URL" => "", "TIMEKEEPING_DATABASE_URL" => "postgres://tk@127.0.0.1/timekeeping_test",
                   "TIMEKEEPING_LIVE" => "0" }
    seen = []
    allow(described_class).to receive(:system) do |env, *args, **opts|
      seen << { env:, args:, opts: }
      true
    end
    runner = described_class.default_proof_runner(root:, caller_env:)

    TimekeepingDemo::Proof::CONTRACT_RUNS.each do |run|
      expect(runner.call(run, env: { "TIMEKEEPING_LIVE" => "1" }, argv: %w[rspec spec])).to be(true)
    end

    expect(seen.map { |call| call[:opts][:chdir] }).to eq(["/srv/app", "/srv/app/timekeeping"])
    expect(seen.map { |call| call[:env]["BUNDLE_GEMFILE"] }).to eq(["/srv/app/Gemfile", "/srv/app/timekeeping/Gemfile"])
    expect(seen.map { |call| call[:env]["TIMEKEEPING_LIVE"] }).to eq(%w[1 1])
    expect(seen.map { |call| call[:env]["RAILS_ENV"] }).to eq(%w[test test])
    expect(seen.pluck(:args)).to all(eq(%w[bundle exec rspec spec]))
  end

  it "USAGE names the proof command and the single-application up" do
    expect(described_class::USAGE).to match(/\bproof\b/)
    expect(described_class::USAGE).to include("up [monolith|timekeeping]")
  end

  it "USAGE names the build command and proof with a row id" do
    expect(described_class::USAGE).to match(/\bbuild\b/)
    expect(described_class::USAGE).to include("proof [<row id>]")
  end

  it "proof with an unknown, lower-case or empty row id answers 64 and runs no row" do
    ["ac4", "AC9", ""].each do |id|
      runner = ->(_run, env:, argv:) { raise "a row ran for #{id.inspect}: #{env.size} #{argv.inspect}" }
      status = nil

      expect do
        status = described_class.run(["proof", id], root: Rails.root.to_s, proof_runner: runner)
      end.to output(/proof \[<row id>\]/).to_stderr.and output("").to_stdout

      expect(status).to eq(described_class::EX_USAGE)
    end
  end
end

RSpec.describe TimekeepingDemo::CLI do
  it "up timekeeping writes a versions file holding the image ID and no credential, password or database URL" do
    root = Rails.root.to_s
    _head, git_status = Open3.capture2("git", "-C", root, "rev-parse", "HEAD")
    skip "the checkout is not a git work tree" unless git_status.success?

    handed_specs = []
    supervisor = Class.new do
      define_method(:prepare) { |specs, *_rest, **_kwargs| handed_specs.concat(Array(specs)) }
      define_method(:run) { |specs, *_rest, **_kwargs| handed_specs.concat(Array(specs)) }
    end.new
    image_id = "sha256:#{'c' * 64}"
    image_builder = Class.new do
      define_method(:build) { |_app| image_id }
    end.new
    caller_env = {
      "PATH" => ENV.fetch("PATH"),
      "DB_USER" => "monolith_versions_user",
      "DB_PASS" => "monolith-versions-db-password",
      "TIMEKEEPING_DATABASE_URL" => "postgres://timekeeping_versions_user:tk-versions-db-password@127.0.0.1:5432/timekeeping_test"
    }

    Dir.mktmpdir("timekeeping-demo-state") do |state_dir|
      status = described_class.run(["up", "timekeeping"], root:, supervisor:, image_builder:, state_dir:, caller_env:)
      expect(status).to eq(0)

      # "No secret value appears on a docker run command line, in versions files or in the containers file, and no port is exposed beyond 127.0.0.1."
      text = File.read(File.join(state_dir, "versions-timekeeping.json"))
      expect(JSON.parse(text).dig("timekeeping", "image")).to eq(image_id)
      secrets = handed_specs.flat_map { |spec| spec.env.values }.select { |value| value.is_a?(String) && value.length >= 12 }
      secrets += ["tk-versions-db-password", "monolith-versions-db-password", caller_env.fetch("TIMEKEEPING_DATABASE_URL")]
      leaked = secrets.reject { |secret| secret == ENV.fetch("PATH") }.any? { |secret| text.include?(secret) }
      expect(leaked).to be(false)
      expect(text).not_to include("PRIVATE KEY")
      expect(text).not_to match(%r{postgres(ql)?://})
    end
  end
end

RSpec.describe TimekeepingDemo::CLI do
  it "up resolves each image once and starts and records only the first resolved ID even when the tag later resolves elsewhere" do
    _, git_status = Open3.capture2("git", "-C", Rails.root.to_s, "rev-parse", "HEAD")
    skip "the checkout is not a git work tree" unless git_status.success?

    # Answers a fresh ID on every call, as a tag rebuilt between lookups would.
    builder = Class.new do
      attr_reader :calls

      def initialize
        @calls = Hash.new(0)
      end

      def build(app)
        @calls[app.to_sym] += 1
        "sha256:#{app}-resolution-#{@calls[app.to_sym]}"
      end
    end.new
    started = []
    supervisor = instance_double(TimekeepingDemo::Supervisor)
    allow(supervisor).to receive(:prepare) { |specs, *_rest, **_kwargs| started.concat(Array(specs)) }
    allow(supervisor).to receive(:run) { |specs, *_rest, **_kwargs| started.concat(Array(specs)) }
    caller_env = {
      "DB_USER" => "monolith_demo_role",
      "TIMEKEEPING_DATABASE_URL" => "postgres://timekeeping_demo_role@127.0.0.1/timekeeping_demo",
      "RAILS_ENV" => "test"
    }

    Dir.mktmpdir("timekeeping-demo-state") do |state_dir|
      status = described_class.run(["up"], root: Rails.root.to_s, supervisor:, image_builder: builder,
                                           state_dir:, caller_env:)

      expect(status).to eq(0)
      # "Right after the build, it resolves the tag once to its image ID with `docker image inspect`."
      expect(builder.calls).to eq(monolith: 1, timekeeping: 1)
      # "It starts every container of that application, prepare included, by that ID."
      expect(started).not_to be_empty
      started.each do |spec|
        expected_id = "sha256:#{spec.app}-resolution-1"
        expect(spec.argv.first(2)).to eq(%w[docker run])
        expect(spec.argv).to include(expected_id)
        expect(spec.argv.grep(/resolution-2|:demo\z/)).to eq([])
      end
      # "`VersionRecord.capture` records the same ID in an `image` field beside the git facts."
      versions = JSON.parse(File.read(File.join(state_dir, "versions.json")))
      expect(versions.dig("monolith", "image")).to eq("sha256:monolith-resolution-1")
      expect(versions.dig("timekeeping", "image")).to eq("sha256:timekeeping-resolution-1")
    end
  end
end

RSpec.describe TimekeepingDemo::CLI do
  it "restarting one application rewrites only its own recorded image ID and leaves the other application's versions file byte-identical" do
    _, git_status = Open3.capture2("git", "-C", Rails.root.to_s, "rev-parse", "HEAD")
    skip "the checkout is not a git work tree" unless git_status.success?

    builder_for = lambda do |ids|
      Class.new do
        define_method(:build) { |app| ids.fetch(app.to_sym) }
      end.new
    end
    supervisor = instance_double(TimekeepingDemo::Supervisor)
    allow(supervisor).to receive(:prepare)
    allow(supervisor).to receive(:run)
    caller_env = {
      "DB_USER" => "monolith_demo_role",
      "TIMEKEEPING_DATABASE_URL" => "postgres://timekeeping_demo_role@127.0.0.1/timekeeping_demo",
      "RAILS_ENV" => "test"
    }

    Dir.mktmpdir("timekeeping-demo-state") do |state_dir|
      run_up = lambda do |app, ids|
        described_class.run(["up", app], root: Rails.root.to_s, supervisor:, image_builder: builder_for.call(ids),
                                         state_dir:, caller_env:)
      end
      monolith_path = File.join(state_dir, "versions-monolith.json")
      timekeeping_path = File.join(state_dir, "versions-timekeeping.json")

      expect(run_up.call("monolith", { monolith: "sha256:monolith-first" })).to eq(0)
      expect(run_up.call("timekeeping", { timekeeping: "sha256:timekeeping-first" })).to eq(0)
      monolith_before = File.binread(monolith_path)
      expect(JSON.parse(monolith_before).dig("monolith", "image")).to eq("sha256:monolith-first")

      # Restart Timekeeping from a rebuilt image while the monolith keeps its prior artifact.
      expect(run_up.call("timekeeping", { timekeeping: "sha256:timekeeping-second" })).to eq(0)

      # "Restarting one application changes the other's recorded image ID." must fail when broken.
      expect(File.binread(monolith_path)).to eq(monolith_before)
      expect(JSON.parse(File.read(timekeeping_path)).dig("timekeeping", "image")).to eq("sha256:timekeeping-second")
    end
  end
end

RSpec.describe TimekeepingDemo::CLI do
  it "a failed image build starts nothing and leaves the application's earlier versions record untouched" do
    failing_builder = Class.new do
      def build(_app)
        raise TimekeepingDemo::ImageBuilder::BuildFailed, "docker build failed"
      end
    end.new
    # A double with no allowed messages fails the example if the CLI prepares or starts anything.
    supervisor = double("timekeeping demo supervisor")
    caller_env = {
      "DB_USER" => "monolith_demo_role",
      "TIMEKEEPING_DATABASE_URL" => "postgres://timekeeping_demo_role@127.0.0.1/timekeeping_demo",
      "RAILS_ENV" => "test"
    }

    Dir.mktmpdir("timekeeping-demo-state") do |state_dir|
      versions_path = File.join(state_dir, "versions-timekeeping.json")
      earlier = "#{JSON.pretty_generate('timekeeping' => { 'image' => 'sha256:timekeeping-earlier' })}\n"
      File.write(versions_path, earlier)

      status = nil
      expect do
        status = described_class.run(["up", "timekeeping"], root: Rails.root.to_s, supervisor:,
                                                            image_builder: failing_builder, state_dir:, caller_env:)
      end.to output.to_stderr_from_any_process

      expect(status).to eq(1)
      # The record names what runs; a build that never ran must not replace it.
      expect(File.read(versions_path)).to eq(earlier)
    end
  end
end

RSpec.describe TimekeepingDemo::CLI do
  it "up resolves each image once and starts and records that first ID even when the tag later resolves to another image" do
    _head, status = Open3.capture2("git", "-C", Rails.root.to_s, "rev-parse", "HEAD")
    skip "the checkout is not a git work tree" unless status.success?

    builds = Hash.new(0)
    image_builder = Object.new
    image_builder.define_singleton_method(:build) do |app|
      builds[app.to_s] += 1
      builds[app.to_s] == 1 ? "sha256:first-#{app}" : "sha256:replaced-#{app}"
    end
    prepared = []
    started = []
    supervisor = instance_double(TimekeepingDemo::Supervisor)
    allow(supervisor).to receive(:prepare) { |specs, *_rest, **_kwargs| prepared.concat(specs) }
    allow(supervisor).to receive(:run) { |specs, *_rest, **_kwargs| started.concat(specs) }
    caller_env = {
      "PATH" => ENV.fetch("PATH", "/usr/bin"),
      "DB_USER" => "monolith_container_user",
      "TIMEKEEPING_DATABASE_URL" => "postgres://timekeeping_container_user@127.0.0.1:5432/timekeeping_demo"
    }

    Dir.mktmpdir("timekeeping-demo-images") do |state_dir|
      expect(described_class.run(["up"], root: Rails.root.to_s, supervisor:, image_builder:, state_dir:, caller_env:))
        .to eq(described_class::EX_OK)

      # "Right after the build, it resolves the tag once to its image ID with `docker image inspect`. It starts every container of that application, prepare included, by that ID."
      expect(builds).to eq("monolith" => 1, "timekeeping" => 1)
      expect(prepared.map(&:app)).to contain_exactly(:monolith, :timekeeping)
      expect(started).not_to be_empty
      (prepared + started).each do |spec|
        expect(spec.argv).to include("sha256:first-#{spec.app}")
        expect(spec.argv.none? { |element| element.include?("sha256:replaced-") }).to be(true)
      end

      # "`VersionRecord.capture` records the same ID in an `image` field beside the git facts."
      versions = JSON.parse(File.read(File.join(state_dir, "versions.json")))
      expect(versions.dig("monolith", "image")).to eq("sha256:first-monolith")
      expect(versions.dig("timekeeping", "image")).to eq("sha256:first-timekeeping")
    end
  end
end

RSpec.describe TimekeepingDemo::CLI do
  it "up monolith builds only the monolith and leaves the recorded Timekeeping image ID byte-identical" do
    _head, status = Open3.capture2("git", "-C", Rails.root.to_s, "rev-parse", "HEAD")
    skip "the checkout is not a git work tree" unless status.success?

    built = []
    image_builder = Object.new
    image_builder.define_singleton_method(:build) do |app|
      built << app.to_s
      "sha256:rebuilt-#{app}"
    end
    started = []
    supervisor = instance_double(TimekeepingDemo::Supervisor)
    allow(supervisor).to receive(:prepare)
    allow(supervisor).to receive(:run) { |specs, *_rest, **_kwargs| started.concat(specs) }
    caller_env = {
      "PATH" => ENV.fetch("PATH", "/usr/bin"),
      "DB_USER" => "monolith_container_user",
      "TIMEKEEPING_DATABASE_URL" => "postgres://timekeeping_container_user@127.0.0.1:5432/timekeeping_demo"
    }

    Dir.mktmpdir("timekeeping-demo-restart") do |state_dir|
      timekeeping_versions = File.join(state_dir, "versions-timekeeping.json")
      prior_text = "#{JSON.pretty_generate('timekeeping' => { 'revision' => 'prior', 'image' => 'sha256:prior-timekeeping' })}\n"
      File.write(timekeeping_versions, prior_text)

      expect(described_class.run(%w[up monolith], root: Rails.root.to_s, supervisor:, image_builder:, state_dir:, caller_env:))
        .to eq(described_class::EX_OK)

      # "Restarting one application changes the other's recorded image ID." must fail when broken.
      expect(built).to eq(["monolith"])
      expect(started.map(&:app).uniq).to eq([:monolith])
      expect(File.read(timekeeping_versions)).to eq(prior_text)
      monolith_versions = JSON.parse(File.read(File.join(state_dir, "versions-monolith.json")))
      expect(monolith_versions.keys).to eq(["monolith"])
      expect(monolith_versions.dig("monolith", "image")).to eq("sha256:rebuilt-monolith")
    end
  end
end

RSpec.describe TimekeepingDemo::CLI do
  it "up refuses with EX_CONFIG before any image build when a database user is missing or both users are equal" do
    timekeeping_url = "postgres://timekeeping_container_user@127.0.0.1:5432/timekeeping_demo"
    # "The launcher refuses to start unless both applications name their database users explicitly and the users differ."
    [
      { "TIMEKEEPING_DATABASE_URL" => timekeeping_url },
      { "DB_USER" => "monolith_container_user", "TIMEKEEPING_DATABASE_URL" => "postgres://127.0.0.1:5432/timekeeping_demo" },
      { "DB_USER" => "timekeeping_container_user", "TIMEKEEPING_DATABASE_URL" => timekeeping_url }
    ].each do |users|
      built = []
      image_builder = Object.new
      image_builder.define_singleton_method(:build) do |app|
        built << app
        "sha256:never"
      end
      supervisor = instance_double(TimekeepingDemo::Supervisor)
      allow(supervisor).to receive(:prepare)
      allow(supervisor).to receive(:run)

      Dir.mktmpdir("timekeeping-demo-users") do |state_dir|
        status = nil
        expect do
          status = described_class.run(["up"], root: Rails.root.to_s, supervisor:, image_builder:, state_dir:,
                                               caller_env: { "PATH" => "/usr/bin" }.merge(users))
        end.to output.to_stderr
        expect(status).to eq(described_class::EX_CONFIG)
        expect(built).to eq([])
        expect(supervisor).not_to have_received(:prepare)
        expect(supervisor).not_to have_received(:run)
        expect(Dir.glob(File.join(state_dir, "versions*.json"))).to eq([])
      end
    end
  end
end

RSpec.describe TimekeepingDemo::CLI do
  it "up timekeeping refuses while another launcher holds the Timekeeping lock, and up monolith still starts" do
    _head, status = Open3.capture2("git", "-C", Rails.root.to_s, "rev-parse", "HEAD")
    skip "the checkout is not a git work tree" unless status.success?

    built = []
    image_builder = Object.new
    image_builder.define_singleton_method(:build) do |app|
      built << app.to_s
      "sha256:locked-#{app}"
    end
    supervisor = instance_double(TimekeepingDemo::Supervisor)
    allow(supervisor).to receive(:prepare)
    allow(supervisor).to receive(:run)
    caller_env = {
      "PATH" => ENV.fetch("PATH", "/usr/bin"),
      "DB_USER" => "monolith_container_user",
      "TIMEKEEPING_DATABASE_URL" => "postgres://timekeeping_container_user@127.0.0.1:5432/timekeeping_demo"
    }

    Dir.mktmpdir("timekeeping-demo-lock") do |state_dir|
      File.open(File.join(state_dir, "timekeeping.lock"), File::RDWR | File::CREAT) do |held|
        expect(held.flock(File::LOCK_EX | File::LOCK_NB)).to be_truthy

        refused = nil
        expect do
          refused = described_class.run(%w[up timekeeping], root: Rails.root.to_s, supervisor:, image_builder:,
                                                            state_dir:, caller_env:)
        end.to output.to_stderr
        expect(refused).to eq(described_class::EX_CONFIG)
        expect(built).to eq([])
        expect(supervisor).not_to have_received(:prepare)
        expect(supervisor).not_to have_received(:run)

        expect(described_class.run(%w[up monolith], root: Rails.root.to_s, supervisor:, image_builder:,
                                                    state_dir:, caller_env:)).to eq(described_class::EX_OK)
        expect(built).to eq(["monolith"])
      end
    end
  end
end

RSpec.describe TimekeepingDemo::CLI do
  it "starts and records only the image ID resolved first when the demo tag is replaced later in the launch" do
    root = Rails.root.to_s
    _, git_status = Open3.capture2("git", "-C", root, "rev-parse", "HEAD")
    skip "the checkout is not a git work tree" unless git_status.success?

    # The builder answers a different ID for any second lookup, as if the tag were rebuilt mid-launch.
    build_calls = Hash.new(0)
    builder = Object.new
    builder.define_singleton_method(:build) do |app|
      build_calls[app] += 1
      build_calls[app] == 1 ? "sha256:first-#{app}" : "sha256:replaced-#{app}"
    end
    seen = []
    supervisor = Object.new
    supervisor.define_singleton_method(:prepare) { |specs, **| seen.concat(specs) }
    supervisor.define_singleton_method(:run) { |specs, **| seen.concat(specs) }
    caller_env = {
      "PATH" => ENV.fetch("PATH", "/usr/bin"),
      "DB_USER" => "monolith_role",
      "TIMEKEEPING_DATABASE_URL" => "postgres://timekeeping_role@127.0.0.1:5432/timekeeping_demo"
    }

    Dir.mktmpdir("timekeeping-demo-state") do |state_dir|
      status = described_class.run(["up", "timekeeping"], root:, supervisor:, image_builder: builder, state_dir:,
                                                          caller_env:)

      # "A tag rebuilt mid-launch therefore cannot split one application across two images or make the record differ from what runs."
      expect(status).to eq(0)
      expect(build_calls).to eq(timekeeping: 1)
      expect(seen).not_to be_empty
      seen.each do |spec|
        expect(spec.argv.first(2)).to eq(%w[docker run])
        expect(spec.argv).to include("sha256:first-timekeeping")
        expect(spec.argv.any? { |argument| argument.include?("replaced") }).to be(false)
      end
      versions = JSON.parse(File.read(File.join(state_dir, "versions-timekeeping.json")))
      expect(versions.dig("timekeeping", "image")).to eq("sha256:first-timekeeping")
    end
  end
end

RSpec.describe TimekeepingDemo::CLI do
  it "restarting the monolith leaves the recorded Timekeeping image ID byte-identical" do
    root = Rails.root.to_s
    _, git_status = Open3.capture2("git", "-C", root, "rev-parse", "HEAD")
    skip "the checkout is not a git work tree" unless git_status.success?

    builder = Object.new
    builder.define_singleton_method(:build) { |app| "sha256:rebuilt-#{app}" }
    supervisor = Object.new
    supervisor.define_singleton_method(:prepare) { |_specs, **| nil }
    supervisor.define_singleton_method(:run) { |_specs, **| nil }
    caller_env = {
      "PATH" => ENV.fetch("PATH", "/usr/bin"),
      "DB_USER" => "monolith_role",
      "TIMEKEEPING_DATABASE_URL" => "postgres://timekeeping_role@127.0.0.1:5432/timekeeping_demo"
    }

    Dir.mktmpdir("timekeeping-demo-state") do |state_dir|
      fixed_path = File.join(state_dir, "versions-timekeeping.json")
      fixed_bytes = "#{JSON.pretty_generate('timekeeping' => { 'image' => 'sha256:earlier-timekeeping' })}\n"
      File.binwrite(fixed_path, fixed_bytes)

      status = described_class.run(["up", "monolith"], root:, supervisor:, image_builder: builder, state_dir:, caller_env:)

      # The issue lists this as a case that must fail: "Restarting one application changes the other's recorded image ID."
      expect(status).to eq(0)
      expect(File.binread(fixed_path)).to eq(fixed_bytes)
      monolith = JSON.parse(File.read(File.join(state_dir, "versions-monolith.json")))
      expect(monolith.dig("monolith", "image")).to eq("sha256:rebuilt-monolith")
      expect(monolith).not_to have_key("timekeeping")
    end
  end
end

RSpec.describe TimekeepingDemo::CLI do
  it "a failed image build starts no container and writes no versions record for that application" do
    builder = Object.new
    builder.define_singleton_method(:build) { |_app| raise TimekeepingDemo::ImageBuilder::BuildFailed, "docker build failed" }
    calls = []
    supervisor = Object.new
    supervisor.define_singleton_method(:prepare) { |specs, **| calls << [:prepare, specs] }
    supervisor.define_singleton_method(:run) { |specs, **| calls << [:run, specs] }
    caller_env = {
      "PATH" => ENV.fetch("PATH", "/usr/bin"),
      "DB_USER" => "monolith_role",
      "TIMEKEEPING_DATABASE_URL" => "postgres://timekeeping_role@127.0.0.1:5432/timekeeping_demo"
    }

    Dir.mktmpdir("timekeeping-demo-state") do |state_dir|
      status = nil
      expect do
        status = described_class.run(["up", "timekeeping"], root: Rails.root.to_s, supervisor:, image_builder: builder,
                                                            state_dir:, caller_env:)
      end.to output.to_stderr_from_any_process

      # "records the same ID with versions": a launch whose image never resolved must not record or start anything.
      expect(status).to eq(TimekeepingDemo::CLI::EX_FAILURE)
      expect(calls).to be_empty
      expect(File.exist?(File.join(state_dir, "versions-timekeeping.json"))).to be(false)
      expect(File.exist?(File.join(state_dir, "versions.json"))).to be(false)
    end
  end
end

RSpec.describe TimekeepingDemo::CLI do
  it "a second live launcher of Timekeeping refuses before building or touching containers while the monolith can still start" do
    root = Rails.root.to_s
    _, git_status = Open3.capture2("git", "-C", root, "rev-parse", "HEAD")
    skip "the checkout is not a git work tree" unless git_status.success?

    built = []
    builder = Object.new
    builder.define_singleton_method(:build) do |app|
      built << app
      "sha256:demo-#{app}"
    end
    started = []
    supervisor = Object.new
    supervisor.define_singleton_method(:prepare) { |specs, **| started.concat(specs) }
    supervisor.define_singleton_method(:run) { |specs, **| started.concat(specs) }
    caller_env = {
      "PATH" => ENV.fetch("PATH", "/usr/bin"),
      "DB_USER" => "monolith_role",
      "TIMEKEEPING_DATABASE_URL" => "postgres://timekeeping_role@127.0.0.1:5432/timekeeping_demo"
    }

    Dir.mktmpdir("timekeeping-demo-state") do |state_dir|
      # Stands in for a live first launcher of Timekeeping holding its lock.
      File.open(File.join(state_dir, "timekeeping.lock"), File::RDWR | File::CREAT) do |lock|
        expect(lock.flock(File::LOCK_EX | File::LOCK_NB)).to be_truthy

        status = nil
        expect do
          status = described_class.run(["up", "timekeeping"], root:, supervisor:, image_builder: builder, state_dir:,
                                                              caller_env:)
        end.to output.to_stderr_from_any_process
        expect(status).to eq(TimekeepingDemo::CLI::EX_CONFIG)
        expect(built).to be_empty
        expect(started).to be_empty

        # The two applications take different locks, so the monolith is still independently deployable.
        expect(described_class.run(["up", "monolith"], root:, supervisor:, image_builder: builder, state_dir:,
                                                       caller_env:)).to eq(0)
        expect(built).to eq([:monolith])
        expect(started.map(&:app).uniq).to eq([:monolith])
      end
    end
  end
end

RSpec.describe TimekeepingDemo::CLI do
  it "equal or missing database users refuse the launch before any image is built" do
    built = []
    builder = Object.new
    builder.define_singleton_method(:build) do |app|
      built << app
      "sha256:demo-#{app}"
    end
    supervisor = double("timekeeping demo supervisor that must start nothing")
    path = ENV.fetch("PATH", "/usr/bin")
    refused_envs = [
      { "PATH" => path, "DB_USER" => "shared_role",
        "TIMEKEEPING_DATABASE_URL" => "postgres://shared_role@127.0.0.1:5432/timekeeping_demo" },
      { "PATH" => path, "TIMEKEEPING_DATABASE_URL" => "postgres://timekeeping_role@127.0.0.1:5432/timekeeping_demo" },
      { "PATH" => path, "DB_USER" => "monolith_role",
        "TIMEKEEPING_DATABASE_URL" => "postgres://127.0.0.1:5432/timekeeping_demo" }
    ]

    Dir.mktmpdir("timekeeping-demo-state") do |state_dir|
      refused_envs.each do |caller_env|
        status = nil
        expect do
          status = described_class.run(["up"], root: Rails.root.to_s, supervisor:, image_builder: builder, state_dir:,
                                               caller_env:)
        end.to output.to_stderr_from_any_process

        # "The launcher refuses to start unless both applications name their database users explicitly and the users differ."
        expect(status).to eq(TimekeepingDemo::CLI::EX_CONFIG)
      end
      expect(built).to be_empty
    end
  end
end

RSpec.describe TimekeepingDemo::CLI, "up with a dotenv file to mount" do
  include_context "with a fixed image ID for every cli_spec up launch"

  def dotenv_mount_specs(caller_env)
    specs = []
    supervisor = Object.new
    supervisor.define_singleton_method(:prepare) { |given, **| specs.concat(given) }
    supervisor.define_singleton_method(:run) { |given, **| specs.concat(given) }
    status = Dir.mktmpdir("timekeeping-demo-state") do |state_dir|
      described_class.run(["up"], root: Rails.root.to_s, supervisor:, state_dir:, caller_env:)
    end
    expect(status).to eq(described_class::EX_OK)
    specs
  end

  it "mounts TIMEKEEPING_DEMO_DOTENV_FILE read-only into every monolith container only, and nothing when it is unset" do
    caller_env = {
      "PATH" => ENV.fetch("PATH", "/usr/bin"),
      "DB_USER" => "monolith_dotenv_role",
      "TIMEKEEPING_DATABASE_URL" => "postgres://timekeeping_dotenv_role@127.0.0.1:5432/timekeeping_demo"
    }
    dotenv_path = File.join(Dir.tmpdir, "conflicting.env.test.local")
    expected_mount = ["--mount", "type=bind,source=#{dotenv_path},target=/rails/.env.test.local,readonly"]

    mounted = dotenv_mount_specs(caller_env.merge("TIMEKEEPING_DEMO_DOTENV_FILE" => dotenv_path))
    monolith = mounted.select { |spec| spec.app == :monolith }
    timekeeping = mounted.select { |spec| spec.app == :timekeeping }
    expect(monolith).not_to be_empty
    expect(timekeeping).not_to be_empty
    monolith.each do |spec|
      expect(spec.argv.each_cons(2).count { |pair| pair == expected_mount }).to eq(1)
    end
    expect(timekeeping.none? { |spec| spec.argv.any? { |argument| argument.include?(dotenv_path) } }).to be(true)
    # The path is a mount source, never a key forwarded into a container.
    expect(mounted.none? { |spec| spec.env.key?("TIMEKEEPING_DEMO_DOTENV_FILE") }).to be(true)

    unmounted = dotenv_mount_specs(caller_env)
    expect(unmounted.none? { |spec| spec.argv.any? { |argument| argument.include?(".env") } }).to be(true)
  end
end

RSpec.describe TimekeepingDemo::CLI do
  # "The section 12.3 contract suite is green after each restart, run through the AC4 row of `bin/timekeeping-demo proof` on the image runtime."
  it "proof AC4 hands the runner only the AC4 row's runs, in order, and answers 0 when they are green" do
    calls = []
    runner = lambda do |run, env:, argv:|
      next true unless argv.first == "rspec"

      calls << run
      File.write(argv[argv.index("--out") + 1],
                 JSON.generate(summary: { example_count: 1, failure_count: 0, pending_count: 0 }))
      env && true
    end
    ac4 = TimekeepingDemo::Proof::ROWS.find { |row| row.id == "AC4" }
    status = nil

    expect do
      status = described_class.run(%w[proof AC4], root: Rails.root.to_s, proof_runner: runner)
    end.to output(/\AAC4 .*green\n\z/).to_stdout

    expect(status).to eq(0)
    expect(calls).to eq(ac4.runs)
  end
end

RSpec.describe TimekeepingDemo::CLI do
  # "The contract suite fails after either restart." is one of the cases that must turn the proof red.
  it "proof AC4 answers 1 when a contract suite fails after a restart" do
    runner = lambda do |run, env:, argv:|
      next true unless argv.first == "rspec"

      failures = run.label == "Timekeeping contract suite" ? 1 : 0
      File.write(argv[argv.index("--out") + 1],
                 JSON.generate(summary: { example_count: 2, failure_count: failures, pending_count: 0 }))
      env && failures.zero?
    end
    status = nil

    expect do
      status = described_class.run(%w[proof AC4], root: Rails.root.to_s, proof_runner: runner)
    end.to output(/AC4 .*RED/).to_stdout

    expect(status).to eq(1)
  end
end

RSpec.describe TimekeepingDemo::CLI do
  # "In the `timekeeping-runtime-live` job, build both images before the specs run"
  it "build builds both application images and prints each application's image ID" do
    builder = instance_double(TimekeepingDemo::ImageBuilder)
    allow(builder).to receive(:build).with(:monolith).and_return("sha256:m")
    allow(builder).to receive(:build).with(:timekeeping).and_return("sha256:t")
    status = nil
    printed = StringIO.new
    original_stdout = $stdout
    begin
      $stdout = printed
      status = described_class.run(["build"], root: Rails.root.to_s, image_builder: builder)
    ensure
      $stdout = original_stdout
    end

    expect(status).to eq(0)
    expect(builder).to have_received(:build).with(:monolith).once
    expect(builder).to have_received(:build).with(:timekeeping).once
    expect(printed.string.lines.map(&:chomp)).to contain_exactly("monolith sha256:m", "timekeeping sha256:t")
  end
end

RSpec.describe TimekeepingDemo::CLI do
  # A failed image build must fail the CI step that runs it.
  it "build answers 1 when an application's image fails to build" do
    builder = instance_double(TimekeepingDemo::ImageBuilder)
    allow(builder).to receive(:build).with(:monolith)
                                     .and_raise(TimekeepingDemo::ImageBuilder::BuildFailed, "docker build failed for monolith")
    allow(builder).to receive(:build).with(:timekeeping).and_return("sha256:t")
    status = nil

    expect do
      status = described_class.run(["build"], root: Rails.root.to_s, image_builder: builder)
    end.to output(/monolith/).to_stderr

    expect(status).to eq(1)
  end
end

RSpec.describe TimekeepingDemo::CLI do
  it "build with an extra argument answers 64 and builds nothing" do
    builder = instance_double(TimekeepingDemo::ImageBuilder)
    allow(builder).to receive(:build)
    status = nil

    expect do
      status = described_class.run(%w[build extra], root: Rails.root.to_s, image_builder: builder)
    end.to output(/\bbuild\b/).to_stderr

    expect(status).to eq(described_class::EX_USAGE)
    expect(builder).not_to have_received(:build)
  end
end

RSpec.describe TimekeepingDemo::CLI do
  # "The contract suite fails after either restart." is listed among the cases that must turn the proof red.
  it "R9: proof AC4 answers 1 when the contract suite fails after the monolith restart only" do
    labels = []
    restarted_monolith = false
    runner = lambda do |run, env:, argv:|
      next true unless argv.first == "rspec"

      labels << run.label
      restarted_monolith ||= run.label == "restart the monolith alone"
      failing = restarted_monolith && run.label == "Timekeeping contract suite"
      File.write(argv[argv.index("--out") + 1],
                 JSON.generate(summary: { example_count: 1, failure_count: failing ? 1 : 0, pending_count: 0 }))
      env && !failing
    end
    status = nil
    expect do
      status = described_class.run(%w[proof AC4], root: Rails.root.to_s, proof_runner: runner)
    end.to output(/AC4/).to_stdout

    expect(status).to eq(1)
    expect(labels).to include("restart the monolith alone")
    expect(labels).not_to include("money guard")
  end
end

RSpec.describe TimekeepingDemo::CLI do
  # "The timekeeping-runtime-live job in .github/workflows/validations.yml builds both images and runs the AC4 proof row on the container runtime, and it is green."
  # One failed build part-way through must fail the step, not pass on the image that did build.
  it "R11: build answers 1 when the Timekeeping image build fails after the monolith built" do
    builder = Object.new
    def builder.build(app)
      raise TimekeepingDemo::ImageBuilder::BuildFailed, "docker build failed for #{app}" if app == :timekeeping

      "sha256:#{'e' * 64}"
    end
    status = nil
    expect do
      status = described_class.run(["build"], root: Rails.root.to_s, image_builder: builder)
    end.to output(/timekeeping/).to_stderr

    expect(status).to eq(1)
  end
end
