# frozen_string_literal: true

require "rails_helper"

RSpec.describe TimekeepingDemo::RuntimePlan, "demo Puma config and blank monolith database keys" do
  let(:demo_runtime_specs) do
    described_class.build(
      root: Rails.root.to_s,
      procfile: Rails.root.join("Procfile.timekeeping").read,
      caller_env: {
        "PATH" => ENV.fetch("PATH", "/usr/bin"),
        "DB_USER" => "monolith_demo_user",
        "TIMEKEEPING_DATABASE_URL" => "postgres://timekeeping_demo_user@127.0.0.1:5432/timekeeping_demo"
      },
      credentials: TimekeepingDemo::Credentials.generate,
      ports: { monolith: 3000, timekeeping: 3100, monolith_reference: 3002 },
      images: { monolith: "sha256:#{'a' * 64}", timekeeping: "sha256:#{'b' * 64}" }
    ).processes
  end

  # "The default worker is not started, because the seeded data already holds queued integration jobs and the default worker would run them."
  it "serves the monolith web app from the demo Puma config, which never starts a Solid Queue supervisor" do
    web = demo_runtime_specs.find { |spec| spec.name == "monolith_web" }

    expect(web.argv).to include("config/puma_timekeeping_demo.rb")
    expect(web.argv).to include("tcp://127.0.0.1:3000")
    expect(Rails.root.join("config/puma_timekeeping_demo.rb").read).not_to match(/^\s*plugin\s+:solid_queue/)
  end

  it "sets the monolith database keys to empty values when the caller omits them, so a local .env cannot fill them" do
    demo_runtime_specs.select { |spec| spec.app == :monolith }.each do |spec|
      expect(spec.env.fetch_values("DATABASE_URL", "DB_PASS", "TIMEKEEPING_DATABASE_URL")).to eq(["", "", ""])
      expect(spec.env.fetch("DB_USER")).to eq("monolith_demo_user")
    end
  end

  it "sets the libpq connection keys to empty values in every monolith process, so a local .env cannot pick its user" do
    demo_runtime_specs.select { |spec| spec.app == :monolith }.each do |spec|
      expect(spec.env.fetch_values("PGUSER", "PGPASSWORD", "PGHOST")).to eq(["", "", ""])
    end
  end

  it "points the libpq service files at a path with no service, so a PGSERVICE from a local .env cannot pick a user" do
    demo_runtime_specs.select { |spec| spec.app == :monolith }.each do |spec|
      expect(spec.env.fetch_values("PGSERVICEFILE", "PGSYSCONFDIR")).to eq([File::NULL, File::NULL])
    end
  end

  it "refuses a database URL that names its user in more than one place" do
    # libpq lets the query user win, Active Record the one before the host, so neither can be checked alone.
    ["postgresql://timekeeping_role@127.0.0.1/timekeeping_demo?user=monolith_role",
     "postgres://timekeeping_role@127.0.0.1/timekeeping_demo?username=monolith_role",
     "postgres://127.0.0.1/timekeeping_demo?user=timekeeping_role&user=monolith_role"].each do |url|
      expect do
        described_class.build(
          root: Rails.root.to_s,
          procfile: Rails.root.join("Procfile.timekeeping").read,
          caller_env: { "DB_USER" => "monolith_role", "TIMEKEEPING_DATABASE_URL" => url },
          credentials: TimekeepingDemo::Credentials.generate,
          ports: { monolith: 3000, timekeeping: 3100, monolith_reference: 3002 },
          images: { monolith: "sha256:#{'a' * 64}", timekeeping: "sha256:#{'b' * 64}" }
        )
      end.to raise_error(TimekeepingDemo::ConfigurationError, /more than one user/)
    end
  end

  it "refuses when neither application names a database user, because each container would fall back to its image's user" do
    expect do
      described_class.build(
        root: Rails.root.to_s,
        procfile: Rails.root.join("Procfile.timekeeping").read,
        caller_env: { "TIMEKEEPING_DATABASE_URL" => "postgres://127.0.0.1:5432/timekeeping_demo" },
        credentials: TimekeepingDemo::Credentials.generate,
        ports: { monolith: 3000, timekeeping: 3100, monolith_reference: 3002 },
        images: { monolith: "sha256:#{'a' * 64}", timekeeping: "sha256:#{'b' * 64}" }
      )
    end.to raise_error(TimekeepingDemo::ConfigurationError, /database user/)
  end

  it "puts no credential or database password in any prepare or process docker run argv element" do
    credentials = TimekeepingDemo::Credentials.generate
    plan = described_class.build(
      root: Rails.root.to_s,
      procfile: Rails.root.join("Procfile.timekeeping").read,
      caller_env: {
        "PATH" => "/usr/bin",
        "DATABASE_URL" => "postgres://monolith_demo:monolith-pw-7f3a@127.0.0.1:5432/miru_test",
        "DB_PASS" => "monolith-pw-7f3a",
        "TIMEKEEPING_DATABASE_URL" => "postgres://timekeeping_demo:tk-pw-91bd@127.0.0.1:5432/timekeeping_test"
      },
      credentials:,
      ports: { monolith: 3000, timekeeping: 3100, monolith_reference: 3002 },
      images: { monolith: "sha256:#{'a' * 64}", timekeeping: "sha256:#{'b' * 64}" }
    )
    secrets = [credentials.private_key_pem, credentials.public_key_pem, credentials.service_token,
               "monolith-pw-7f3a", "tk-pw-91bd",
               "postgres://timekeeping_demo:tk-pw-91bd@127.0.0.1:5432/timekeeping_test"]
    # PEM bodies are matched line by line so a partial key on argv is still caught.
    fragments = secrets.flat_map { |secret| secret.lines.map(&:strip) }.reject { |line| line.length < 8 || line.start_with?("-----") }

    specs = plan.prepares + plan.processes
    expect(plan.prepares.map(&:app)).to contain_exactly(:monolith, :timekeeping)
    specs.each do |spec|
      # "No secret value appears on a docker run command line, in versions files or in the containers file, and no port is exposed beyond 127.0.0.1."
      # Reported as a boolean so a failure never prints a secret.
      leaked = spec.argv.any? { |element| fragments.any? { |fragment| element.include?(fragment) } }
      expect(leaked).to be(false), "#{spec.name}: an argv element holds a secret value"
    end
  end

  it "keeps the private key out of every Timekeeping container and TIMEKEEPING_DATABASE_URL out of every monolith container" do
    credentials = TimekeepingDemo::Credentials.generate
    timekeeping_url = "postgres://timekeeping_demo:tk-pw-91bd@127.0.0.1:5432/timekeeping_test"
    plan = described_class.build(
      root: Rails.root.to_s,
      procfile: Rails.root.join("Procfile.timekeeping").read,
      caller_env: { "PATH" => "/usr/bin", "DB_USER" => "monolith_demo", "TIMEKEEPING_DATABASE_URL" => timekeeping_url },
      credentials:,
      ports: { monolith: 3000, timekeeping: 3100, monolith_reference: 3002 },
      images: { monolith: "sha256:#{'a' * 64}", timekeeping: "sha256:#{'b' * 64}" }
    )
    private_key_body = credentials.private_key_pem.lines.map(&:strip).reject { |line| line.start_with?("-----") }.max_by(&:length)
    specs = plan.prepares + plan.processes
    timekeeping_specs = specs.select { |spec| spec.app == :timekeeping }
    monolith_specs = specs.select { |spec| spec.app == :monolith }
    expect(timekeeping_specs).not_to be_empty
    expect(monolith_specs).not_to be_empty

    # "Timekeeping's container never receives the monolith private key, and the monolith's container never receives TIMEKEEPING_DATABASE_URL."
    # Booleans only, so a failure never prints the key or the URL.
    timekeeping_specs.each do |spec|
      holds_key = (spec.env.values + spec.argv).any? { |value| value.include?(private_key_body) }
      expect(holds_key).to be(false), "#{spec.name} holds the monolith private key"
    end
    monolith_specs.each do |spec|
      holds_url = (spec.env.values + spec.argv).any? { |value| value.include?("tk-pw-91bd") || value.include?("timekeeping_test") }
      expect(holds_url).to be(false), "#{spec.name} holds a TIMEKEEPING_DATABASE_URL value"
      expect(spec.env.fetch("TIMEKEEPING_DATABASE_URL", "")).to eq("")
    end
  end

  it "renders docker run argv that publishes no port, uses only bare -e KEY and forwards no host toolchain key" do
    images = { monolith: "sha256:#{'a' * 64}", timekeeping: "sha256:#{'b' * 64}" }
    plan = described_class.build(
      root: Rails.root.to_s,
      procfile: Rails.root.join("Procfile.timekeeping").read,
      caller_env: {
        "PATH" => "/usr/bin", "HOME" => "/home/dev", "GEM_HOME" => "/home/dev/.gem", "BUNDLE_GEMFILE" => "/home/dev/Gemfile",
        "DB_USER" => "monolith_demo",
        "TIMEKEEPING_DATABASE_URL" => "postgres://timekeeping_demo@127.0.0.1:5432/timekeeping_test"
      },
      credentials: TimekeepingDemo::Credentials.generate,
      ports: { monolith: 3000, timekeeping: 3100, monolith_reference: 3002 },
      images:
    )

    (plan.prepares + plan.processes).each do |spec|
      argv = spec.argv
      # "Pass each key as `-e KEY`, with its value carried in the spawned process environment, never on the command line."
      expect(argv.first(7)).to eq(["docker", "run", "--rm", "--network", "host", "--name", "timekeeping-demo-#{spec.name}"])
      expect(argv).to include(images.fetch(spec.app))
      # "No port is published on 0.0.0.0."
      expect(argv & ["-p", "--publish", "-P", "--publish-all", "--env-file"]).to eq([]), "#{spec.name} publishes a port or reads an env file"
      expect(argv.any? { |element| element.start_with?("--publish=", "-p=", "--env-file=") }).to be(false)
      expect(argv.any? { |element| element.include?("0.0.0.0") }).to be(false), "#{spec.name} binds to 0.0.0.0"

      forwarded = argv.each_cons(2).filter_map { |flag, key| key if flag == "-e" }
      expect(forwarded.none? { |key| key.include?("=") }).to be(true), "#{spec.name} passes a value with -e KEY=VALUE"
      # "Do not pass host toolchain keys (PATH, GEM_HOME, BUNDLE_GEMFILE) into containers."
      expect(forwarded & %w[PATH GEM_HOME GEM_PATH BUNDLE_GEMFILE BUNDLE_PATH BUNDLE_APP_CONFIG]).to eq([])
      # A key forwarded bare reaches the container only when the spawn env holds it.
      expect(forwarded.all? { |key| spec.env.key?(key) }).to be(true), "#{spec.name} forwards a key its spawn env lacks"
    end
  end

  it "refuses a missing or shared explicit database user without echoing a database URL or password" do
    timekeeping_url = "postgres://timekeeping_demo:tk-pw-91bd@127.0.0.1:5432/timekeeping_test"
    refused = {
      "monolith user missing" => { "TIMEKEEPING_DATABASE_URL" => timekeeping_url },
      "monolith user blank" => { "DB_USER" => "  ", "TIMEKEEPING_DATABASE_URL" => timekeeping_url },
      "timekeeping user missing" => { "DB_USER" => "monolith_demo",
                                       "TIMEKEEPING_DATABASE_URL" => "postgres://127.0.0.1:5432/timekeeping_test" },
      "users equal" => { "DATABASE_URL" => "postgres://shared_role:mono-pw-55c1@127.0.0.1:5432/miru_test",
                         "TIMEKEEPING_DATABASE_URL" => "postgres://shared_role:tk-pw-91bd@127.0.0.1:5432/timekeeping_test" }
    }

    # "The container launcher must raise `ConfigurationError` unless both applications name their database users explicitly, and it must still refuse equal users."
    refused.each do |label, caller_env|
      error = nil
      begin
        described_class.ensure_separate_database_users!(caller_env)
      rescue TimekeepingDemo::ConfigurationError => e
        error = e
      end
      expect(error).not_to be_nil, "#{label}: expected ConfigurationError"
      leaked = ["tk-pw-91bd", "mono-pw-55c1", "postgres://"].any? { |secret| error.message.include?(secret) }
      expect(leaked).to be(false), "#{label}: the error message echoes a database URL or password"
    end

    expect do
      described_class.ensure_separate_database_users!(
        "DB_USER" => "monolith_demo", "TIMEKEEPING_DATABASE_URL" => timekeeping_url
      )
    end.not_to raise_error
  end

  it "renders one db:prepare container per application and one container per Procfile line, each started by docker run with that application's resolved image ID" do
    images = { monolith: "sha256:#{'a' * 64}", timekeeping: "sha256:#{'b' * 64}" }
    procfile = Rails.root.join("Procfile.timekeeping").read
    plan = described_class.build(
      root: Rails.root.to_s,
      procfile:,
      caller_env: {
        "PATH" => "/usr/bin",
        "DB_USER" => "monolith_container_user",
        "TIMEKEEPING_DATABASE_URL" => "postgres://timekeeping_container_user@127.0.0.1:5432/timekeeping_demo"
      },
      credentials: TimekeepingDemo::Credentials.generate,
      ports: { monolith: 3000, timekeeping: 3100, monolith_reference: 3002 },
      images:
    )
    procfile_names = procfile.each_line.map(&:strip).reject { |line| line.empty? || line.start_with?("#") }
                             .map { |line| line.split(":", 2).first }

    # "with every Procfile.timekeeping process and each database preparation run as a container."
    expect(plan.processes.map(&:name)).to match_array(procfile_names)
    expect(plan.prepares.map(&:app)).to contain_exactly(:monolith, :timekeeping)

    # "Have it render, per application, a prepare command (`bin/rails db:prepare`) and each process's command, both as `docker run --rm --network host --name timekeeping-demo-<process> <image id> ...`."
    (plan.prepares + plan.processes).each do |spec|
      image = images.fetch(spec.app)
      expect(spec.argv.first(7)).to eq(["docker", "run", "--rm", "--network", "host", "--name", "timekeeping-demo-#{spec.name}"])
      expect(spec.argv.count(image)).to eq(1)
      expect(spec.argv).not_to include("miru-monolith:demo", "miru-timekeeping:demo")
      other_image = images.fetch((%i[monolith timekeeping] - [spec.app]).first)
      expect(spec.argv).not_to include(other_image)
    end
    plan.prepares.each do |spec|
      after_image = spec.argv.drop(spec.argv.index(images.fetch(spec.app)) + 1)
      expect(after_image).to eq(%w[bin/rails db:prepare])
    end
  end

  it "keeps every secret value off every docker run argv and forwards each container key as a bare -e KEY whose value is in the spawn env" do
    credentials = TimekeepingDemo::Credentials.generate
    timekeeping_url = "postgres://timekeeping_container_user:tk_container_secret@127.0.0.1:5432/timekeeping_demo"
    plan = described_class.build(
      root: Rails.root.to_s,
      procfile: Rails.root.join("Procfile.timekeeping").read,
      caller_env: {
        "PATH" => "/usr/bin",
        "DB_USER" => "monolith_container_user",
        "DB_PASS" => "monolith_container_secret",
        "TIMEKEEPING_DATABASE_URL" => timekeeping_url
      },
      credentials:,
      ports: { monolith: 3000, timekeeping: 3100, monolith_reference: 3002 },
      images: { monolith: "sha256:#{'c' * 64}", timekeeping: "sha256:#{'d' * 64}" }
    )
    secrets = [*credentials.to_env.values, timekeeping_url, "tk_container_secret", "monolith_container_secret"]
              .reject { |value| value.to_s.strip.empty? }

    (plan.prepares + plan.processes).each do |spec|
      # "Pass each key as `-e KEY`, with its value carried in the spawned process environment, never on the command line."
      leaked = spec.argv.any? { |element| secrets.any? { |secret| element.include?(secret) } }
      expect(leaked).to be(false), "#{spec.name}: an argv element holds a secret value"

      forwarded = spec.argv.each_cons(2).filter_map { |flag, key| key if flag == "-e" }
      expect(forwarded).not_to be_empty
      expect(forwarded).to all(match(/\A[A-Z_][A-Z0-9_]*\z/))
      forwarded.each { |key| expect(spec.env).to have_key(key), "#{spec.name}: -e #{key} has no value in the spawn env" }

      # "No port is published on 0.0.0.0."
      expect(spec.argv & %w[-p --publish -P --publish-all --env-file]).to eq([])
      expect(spec.argv.none? { |element| element.start_with?("--publish=", "--env-file=") }).to be(true)
      expect(spec.argv.none? { |element| element.include?("0.0.0.0") }).to be(true)
    end
  end

  it "never gives a Timekeeping container the private key nor a monolith container a TIMEKEEPING_DATABASE_URL value, and forwards no host toolchain key" do
    credentials = TimekeepingDemo::Credentials.generate
    timekeeping_url = "postgres://timekeeping_container_user@127.0.0.1:5432/timekeeping_demo"
    plan = described_class.build(
      root: Rails.root.to_s,
      procfile: Rails.root.join("Procfile.timekeeping").read,
      caller_env: {
        "PATH" => "/usr/bin",
        "HOME" => "/home/demo",
        "GEM_HOME" => "/home/demo/.gem",
        "BUNDLE_GEMFILE" => "/home/demo/Gemfile",
        "DB_USER" => "monolith_container_user",
        "TIMEKEEPING_DATABASE_URL" => timekeeping_url
      },
      credentials:,
      ports: { monolith: 3000, timekeeping: 3100, monolith_reference: 3002 },
      images: { monolith: "sha256:#{'e' * 64}", timekeeping: "sha256:#{'f' * 64}" }
    )
    private_key = credentials.to_env.fetch("TIMEKEEPING_TOKEN_PRIVATE_KEY")
    specs = plan.prepares + plan.processes

    # "Timekeeping's container never receives the monolith private key, and the monolith's container never receives TIMEKEEPING_DATABASE_URL."
    specs.select { |spec| spec.app == :timekeeping }.each do |spec|
      holds_key = spec.env.values.any? { |value| value.include?(private_key) } ||
                  spec.argv.any? { |element| element.include?(private_key) }
      expect(holds_key).to be(false), "#{spec.name} holds the monolith private key"
    end
    specs.select { |spec| spec.app == :monolith }.each do |spec|
      expect(spec.env.fetch("TIMEKEEPING_DATABASE_URL", "")).to eq("")
      expect(spec.env.values.none? { |value| value.include?(timekeeping_url) }).to be(true)
    end

    # "Do not pass host toolchain keys (PATH, GEM_HOME, BUNDLE_GEMFILE) into containers."
    specs.each do |spec|
      forwarded = spec.argv.each_cons(2).filter_map { |flag, key| key if flag == "-e" }
      expect(forwarded & %w[PATH GEM_HOME GEM_PATH BUNDLE_GEMFILE BUNDLE_PATH BUNDLE_APP_CONFIG]).to eq([])
      expect(forwarded).to include("RAILS_ENV")
    end
  end

  it "refuses a missing monolith user, a missing Timekeeping user or equal users, and accepts two different explicit users" do
    with_user = "postgres://timekeeping_container_user:tk_secret_value@127.0.0.1:5432/timekeeping_demo"
    without_user = "postgres://127.0.0.1:5432/timekeeping_demo"

    # "The container launcher must raise `ConfigurationError` unless both applications name their database users explicitly, and it must still refuse equal users."
    refused = {
      "monolith user missing" => { "TIMEKEEPING_DATABASE_URL" => with_user },
      "monolith user blank" => { "DB_USER" => "", "DATABASE_URL" => "", "TIMEKEEPING_DATABASE_URL" => with_user },
      "Timekeeping user missing" => { "DB_USER" => "monolith_container_user", "TIMEKEEPING_DATABASE_URL" => without_user },
      "equal users" => { "DB_USER" => "timekeeping_container_user", "TIMEKEEPING_DATABASE_URL" => with_user },
      "equal users through DATABASE_URL" => {
        "DATABASE_URL" => "postgres://timekeeping_container_user@127.0.0.1:5432/miru_demo",
        "TIMEKEEPING_DATABASE_URL" => with_user
      }
    }
    refused.each do |label, caller_env|
      expect { described_class.ensure_separate_database_users!(caller_env) }
        .to raise_error(TimekeepingDemo::ConfigurationError) { |error|
          expect(error.message).not_to include("tk_secret_value"), "#{label}: the message echoes a database URL"
        }
    end

    expect(described_class.ensure_separate_database_users!(
             { "DB_USER" => "monolith_container_user", "TIMEKEEPING_DATABASE_URL" => with_user }
           )).to be_nil
  end

  it "every forwarded container key is present in the docker client environment so a blanked key cannot be filled by the image or a dotenv file" do
    plan = described_class.build(
      root: Rails.root.to_s,
      procfile: Rails.root.join("Procfile.timekeeping").read,
      caller_env: {
        "PATH" => ENV.fetch("PATH", "/usr/bin"),
        "DB_USER" => "monolith_role",
        "TIMEKEEPING_DATABASE_URL" => "postgres://timekeeping_role@127.0.0.1:5432/timekeeping_demo"
      },
      credentials: TimekeepingDemo::Credentials.generate,
      ports: { monolith: 3000, timekeeping: 3100, monolith_reference: 3002 },
      images: { monolith: "sha256:monolith-image", timekeeping: "sha256:timekeeping-image" }
    )
    specs = plan.prepares + plan.processes
    expect(specs.map(&:app).uniq).to contain_exactly(:monolith, :timekeeping)

    specs.each do |spec|
      forwarded = spec.argv.each_cons(2).filter_map { |flag, key| key if flag == "-e" }
      # "Pass each key as `-e KEY`, with its value carried in the spawned process environment, never on the command line."
      expect(forwarded.none? { |key| key.include?("=") }).to be(true)
      # docker sets nothing for `-e KEY` when KEY is absent from its own environment.
      expect(forwarded - spec.env.keys).to eq([])
      expect(spec.argv.none? { |argument| argument.start_with?("--env-file") }).to be(true)
    end

    specs.select { |spec| spec.app == :monolith }.each do |spec|
      forwarded = spec.argv.each_cons(2).filter_map { |flag, key| key if flag == "-e" }
      expect(forwarded).to include("PGUSER", "PGPASSWORD", "PGHOST", "TIMEKEEPING_DATABASE_URL", "RAILS_ENV")
      expect(spec.env.fetch_values("PGUSER", "PGPASSWORD", "PGHOST", "TIMEKEEPING_DATABASE_URL")).to eq(["", "", "", ""])
    end
  end

  it "blank or whitespace database users never pass the explicit-user check and the refusal carries no URL" do
    timekeeping_url = "postgres://timekeeping_role@127.0.0.1:5432/timekeeping_demo"
    refused = [
      { "DB_USER" => "   ", "DATABASE_URL" => "", "TIMEKEEPING_DATABASE_URL" => timekeeping_url },
      { "DB_USER" => "", "DATABASE_URL" => "postgres://127.0.0.1:5432/miru_demo",
        "TIMEKEEPING_DATABASE_URL" => timekeeping_url },
      { "DB_USER" => "monolith_role", "TIMEKEEPING_DATABASE_URL" => "postgres://127.0.0.1:5432/timekeeping_demo?user=" },
      { "DATABASE_URL" => "postgres://shared_role@127.0.0.1:5432/miru_demo", "DB_USER" => "other_role",
        "TIMEKEEPING_DATABASE_URL" => "postgres://shared_role@127.0.0.1:5432/timekeeping_demo" }
    ]

    # "The container launcher must raise `ConfigurationError` unless both applications name their database users explicitly, and it must still refuse equal users."
    refused.each do |caller_env|
      expect { described_class.ensure_separate_database_users!(caller_env) }
        .to raise_error(TimekeepingDemo::ConfigurationError) { |error| expect(error.message).not_to include("postgres://") }
    end
    expect(described_class.ensure_separate_database_users!(
             "DB_USER" => "monolith_role", "TIMEKEEPING_DATABASE_URL" => timekeeping_url
           )).to be_nil
  end

  context "more tests 2", "demo Puma config and blank monolith database keys" do
    it "binds the reference listener to loopback and points only Timekeeping's reference URL at it without the service token in any argument" do
      credentials = TimekeepingDemo::Credentials.generate
      processes = described_class.build(
        root: Rails.root.to_s,
        procfile: Rails.root.join("Procfile.timekeeping").read,
        caller_env: {
          "PATH" => ENV.fetch("PATH", "/usr/bin"),
          "DB_USER" => "monolith_demo_user",
          "TIMEKEEPING_DATABASE_URL" => "postgres://timekeeping_demo_user@127.0.0.1:5432/timekeeping_demo"
        },
        credentials:,
        ports: { monolith: 3000, timekeeping: 3100, monolith_reference: 3002 },
        images: { monolith: "sha256:#{'a' * 64}", timekeeping: "sha256:#{'b' * 64}" }
      ).processes

      listener = processes.find { |spec| spec.name == "monolith_reference" }
      expect(listener).not_to be_nil
      expect(listener.app).to eq(:monolith)
      expect(listener.argv).to include("tcp://127.0.0.1:3002")
      expect(listener.argv.join(" ")).not_to include("0.0.0.0")

      timekeeping_env = processes.find { |spec| spec.name == "timekeeping_web" }.env
      expect(timekeeping_env.fetch("MONOLITH_REFERENCE_URL")).to eq("http://127.0.0.1:3002")
      expect(timekeeping_env.fetch("MONOLITH_SNAPSHOT_URL")).to eq("http://127.0.0.1:3000")

      processes.each do |spec|
        expect(spec.argv.join(" ")).not_to include(credentials.service_token)
      end
    end
  end

  context "more tests 3", "demo Puma config and blank monolith database keys" do
    it "points Timekeeping's reference reads at the dedicated loopback listener while snapshots stay on the web port" do
      processes = described_class.build(
        root: Rails.root.to_s,
        procfile: Rails.root.join("Procfile.timekeeping").read,
        caller_env: {
          "PATH" => ENV.fetch("PATH", "/usr/bin"),
          "DB_USER" => "monolith_demo_user",
          "TIMEKEEPING_DATABASE_URL" => "postgres://timekeeping_demo_user@127.0.0.1:5432/timekeeping_demo"
        },
        credentials: TimekeepingDemo::Credentials.generate,
        ports: { monolith: 3000, timekeeping: 3100, monolith_reference: 3002 },
        images: { monolith: "sha256:#{'a' * 64}", timekeeping: "sha256:#{'b' * 64}" }
      ).processes

      listener = processes.find { |spec| spec.name == "monolith_reference" }
      expect(listener.app).to eq(:monolith)
      expect(listener.argv).to include("tcp://127.0.0.1:3002", "config/timekeeping_reference.ru")
      expect(listener.argv.join(" ")).not_to include("0.0.0.0")

      processes.select { |spec| spec.app == :timekeeping }.each do |spec|
        expect(spec.env.fetch("MONOLITH_REFERENCE_URL")).to eq("http://127.0.0.1:3002")
        expect(spec.env.fetch("MONOLITH_SNAPSHOT_URL")).to eq("http://127.0.0.1:3000")
      end
    end
  end

  context "more tests 4", "demo Puma config and blank monolith database keys" do
    # "At the shipped settings (`WEB_CONCURRENCY=2`, `RAILS_MAX_THREADS=5`), 20 and 32 writers in flight at once, each making 10 creates, all get 2xx answers, and the entries stored equal the 2xx answers."
    it "passes the caller's WEB_CONCURRENCY and RAILS_MAX_THREADS to every monolith process and to no Timekeeping process" do
      build_with = lambda do |extra_env|
        described_class.build(
          root: Rails.root.to_s,
          procfile: Rails.root.join("Procfile.timekeeping").read,
          caller_env: {
            "PATH" => ENV.fetch("PATH", "/usr/bin"),
            "DB_USER" => "monolith_demo_user",
            "TIMEKEEPING_DATABASE_URL" => "postgres://timekeeping_demo_user@127.0.0.1:5432/timekeeping_demo"
          }.merge(extra_env),
          credentials: TimekeepingDemo::Credentials.generate,
          ports: { monolith: 3000, timekeeping: 3100, monolith_reference: 3002 },
          images: { monolith: "sha256:#{'a' * 64}", timekeeping: "sha256:#{'b' * 64}" }
        ).processes
      end

      shipped = build_with.call("WEB_CONCURRENCY" => "2", "RAILS_MAX_THREADS" => "5")
      monolith = shipped.select { |spec| spec.app == :monolith }
      expect(monolith.map(&:name)).to include("monolith_web", "monolith_reference")
      monolith.each do |spec|
        expect(spec.env.fetch_values("WEB_CONCURRENCY", "RAILS_MAX_THREADS")).to eq(%w[2 5])
      end
      shipped.select { |spec| spec.app == :timekeeping }.each do |spec|
        expect(spec.env.keys & %w[WEB_CONCURRENCY RAILS_MAX_THREADS]).to be_empty
      end

      build_with.call({}).each do |spec|
        expect(spec.env.keys & %w[WEB_CONCURRENCY RAILS_MAX_THREADS]).to be_empty
      end
    end
  end
end

RSpec.describe TimekeepingDemo::RuntimePlan do
  # "The runtime therefore starts the monolith web app, the Timekeeping web app, the Timekeeping relay worker,
  # the monolith relay worker and the invoice-operation worker, and nothing else."
  # The monolith's reference listener runs beside them, so Timekeeping's
  # reference read never waits for a monolith web thread.
  it "builds exactly the two web apps, the reference listener, both relay workers and the invoice-operation worker from Procfile.timekeeping" do
    root = Rails.root.to_s
    caller_env = {
      "PATH" => ENV.fetch("PATH"),
      "HOME" => Dir.home,
      "DB_USER" => "monolith_demo",
      "TIMEKEEPING_DATABASE_URL" => "postgres://timekeeping_demo@127.0.0.1/timekeeping_demo"
    }

    specs = described_class.build(
      root:,
      procfile: File.read(Rails.root.join("Procfile.timekeeping")),
      caller_env:,
      credentials: TimekeepingDemo::Credentials.generate,
      ports: { monolith: 3000, timekeeping: 3100, monolith_reference: 3002 },
      images: { monolith: "sha256:#{'a' * 64}", timekeeping: "sha256:#{'b' * 64}" }
    ).processes

    expect(specs.map(&:name)).to contain_exactly(
      "monolith_web", "monolith_reference", "monolith_relay", "monolith_invoice_operations", "timekeeping_web",
      "timekeeping_relay"
    )
    expect(specs.map(&:name).uniq.size).to eq(6)
    # "The default worker is not started, because the seeded data already holds queued integration jobs and the default worker would run them."
    specs.each do |spec|
      expect(spec.argv).not_to include("config/solid_queue.yml")
      expect(spec.argv.join(" ")).not_to match(/\bqueues?\b.*\bdefault\b/)
    end
  end

  # "In the local demo each application reads these keys from its own process environment, and the two
  # applications share no database credential."
  it "gives each application only its own database credential and keeps the private key in the monolith" do
    credentials = TimekeepingDemo::Credentials.generate
    caller_env = {
      "PATH" => ENV.fetch("PATH"),
      "HOME" => Dir.home,
      "DATABASE_URL" => "postgres://monolith_demo@127.0.0.1/miru_web_development",
      "DB_USER" => "monolith_demo",
      "DB_PASS" => "monolith-pass",
      "TIMEKEEPING_DATABASE_URL" => "postgres://timekeeping_demo@127.0.0.1/timekeeping_demo",
      "TIMEKEEPING_TEST_HOOKS" => "1",
      "UNRELATED_SECRET_FOR_DEMO_SPEC" => "must-not-leak"
    }

    specs = described_class.build(
      root: Rails.root.to_s,
      procfile: File.read(Rails.root.join("Procfile.timekeeping")),
      caller_env:,
      credentials:,
      ports: { monolith: 3000, timekeeping: 3100, monolith_reference: 3002 },
      images: { monolith: "sha256:#{'a' * 64}", timekeeping: "sha256:#{'b' * 64}" }
    ).processes
    monolith, timekeeping = specs.partition { |spec| spec.app == :monolith }

    expect(monolith.map(&:name)).to contain_exactly("monolith_web", "monolith_reference", "monolith_relay",
                                                    "monolith_invoice_operations")
    expect(timekeeping.map(&:name)).to contain_exactly("timekeeping_web", "timekeeping_relay")

    timekeeping.each do |spec|
      expect(spec.env["TIMEKEEPING_DATABASE_URL"]).to eq(caller_env["TIMEKEEPING_DATABASE_URL"])
      expect(spec.env).not_to include("DATABASE_URL", "DB_USER", "DB_PASS", "TIMEKEEPING_TOKEN_PRIVATE_KEY")
      expect(spec.env.values.join("\n")).not_to include("monolith-pass")
      expect(spec.env["TIMEKEEPING_TOKEN_PUBLIC_KEY"]).to eq(credentials.public_key_pem)
      expect(spec.env["TIMEKEEPING_SERVICE_TOKEN"]).to eq(credentials.service_token)
    end

    monolith.each do |spec|
      expect(spec.env["DATABASE_URL"]).to eq(caller_env["DATABASE_URL"])
      expect(spec.env["TIMEKEEPING_DATABASE_URL"].to_s).to be_empty
      expect(spec.env["TIMEKEEPING_TOKEN_PRIVATE_KEY"]).to eq(credentials.private_key_pem)
      expect(spec.env["TIMEKEEPING_SERVICE_TOKEN"]).to eq(credentials.service_token)
    end

    specs.each do |spec|
      expect(spec.env).not_to include("TIMEKEEPING_TEST_HOOKS", "UNRELATED_SECRET_FOR_DEMO_SPEC")
    end
  end

  it "refuses to build when both applications would connect as the same database user" do
    procfile = Rails.root.join("Procfile.timekeeping").read
    credentials = TimekeepingDemo::Credentials.generate

    # "In the local demo each application reads these keys from its own process environment, and the two applications share no database credential."
    shared_by_url = {
      "DATABASE_URL" => "postgres://shared_user@127.0.0.1:5432/miru_demo",
      "TIMEKEEPING_DATABASE_URL" => "postgres://shared_user@127.0.0.1:5432/timekeeping_demo"
    }
    shared_by_db_user = {
      "DB_USER" => "shared_user",
      "DB_PASS" => "pw",
      "TIMEKEEPING_DATABASE_URL" => "postgres://shared_user@127.0.0.1:5432/timekeeping_demo"
    }

    # libpq and Active Record also read the user from a `user` query parameter.
    shared_by_query_user = {
      "DATABASE_URL" => "postgres://shared_user@127.0.0.1:5432/miru_demo",
      "TIMEKEEPING_DATABASE_URL" => "postgres://127.0.0.1:5432/timekeeping_demo?sslmode=disable&user=shared_user"
    }

    [shared_by_url, shared_by_db_user, shared_by_query_user].each do |caller_env|
      expect do
        described_class.build(root: Rails.root.to_s, procfile:, caller_env:, credentials:,
                              ports: { monolith: 3000, timekeeping: 3100, monolith_reference: 3002 },
                              images: { monolith: "sha256:#{'a' * 64}", timekeeping: "sha256:#{'b' * 64}" })
      end.to raise_error(TimekeepingDemo::ConfigurationError)
    end
  end

  it "mounts the monolith storage volume and the Timekeeping tmp directory, each only into its own application, and binds loopback only" do
    root = Rails.root.to_s
    plan = described_class.build(
      root:,
      procfile: File.read(Rails.root.join("Procfile.timekeeping")),
      caller_env: {
        "PATH" => ENV.fetch("PATH"),
        "HOME" => Dir.home,
        "DB_USER" => "monolith_demo",
        "TIMEKEEPING_DATABASE_URL" => "postgres://timekeeping_demo@127.0.0.1/timekeeping_demo"
      },
      credentials: TimekeepingDemo::Credentials.generate,
      ports: { monolith: 3000, timekeeping: 3100, monolith_reference: 3002 },
      images: { monolith: "sha256:#{'a' * 64}", timekeeping: "sha256:#{'b' * 64}" }
    )
    specs = plan.processes
    storage = ["type=volume,source=timekeeping-demo-monolith-storage,target=/rails/storage",
               "type=volume,source=timekeeping-demo-monolith-test-storage,target=/rails/tmp/storage"]
    hooks = "type=bind,source=#{File.join(root, 'timekeeping', 'tmp')},target=/app/timekeeping/tmp"

    (plan.prepares + specs).each do |spec|
      mounts = spec.argv.each_cons(2).filter_map { |flag, value| value if flag == "--mount" }
      expect(mounts).to eq(spec.app == :monolith ? storage : [hooks])
      expect(spec.argv.join(" ")).not_to include("0.0.0.0")
    end

    monolith_urls = specs.find { |spec| spec.name == "monolith_relay" }.env
    expect(monolith_urls.fetch("TIMEKEEPING_BASE_URL")).to eq("http://127.0.0.1:3100")
    timekeeping_env = specs.find { |spec| spec.name == "timekeeping_relay" }.env
    expect(timekeeping_env.fetch("MONOLITH_SNAPSHOT_URL")).to start_with("http://127.0.0.1:3000")
    expect(timekeeping_env.fetch("MONOLITH_REFERENCE_URL")).to start_with("http://127.0.0.1:3002")
  end

  it "mounts a monolith volume at the storage root of each Rails environment the demo runs in" do
    image_root = Pathname("/rails")
    services = ActiveSupport::ConfigurationFile.parse(Rails.root.join("config/storage.yml"))
    # config/environments/development.rb selects :local, test.rb selects :test.
    roots = %w[local test].map do |service|
      image_root.join(Pathname(services.fetch(service).fetch("root")).relative_path_from(Rails.root)).to_s
    end
    volume_targets = described_class::APPLICATIONS.fetch(:monolith).fetch(:mounts).filter_map do |mount|
      mount.fetch(:target) if mount.fetch(:type) == "volume"
    end

    expect(volume_targets).to match_array(roots)
  end

  it "passes no test hooks or unrelated caller secrets and binds every process to loopback" do
    specs = described_class.build(
      root: Rails.root.to_s,
      procfile: File.read(Rails.root.join("Procfile.timekeeping")),
      caller_env: {
        "PATH" => ENV.fetch("PATH", "/usr/bin"),
        "DB_USER" => "monolith_user",
        "TIMEKEEPING_DATABASE_URL" => "postgres://timekeeping_user@127.0.0.1:5432/timekeeping_development",
        "TIMEKEEPING_TEST_HOOKS" => "1",
        "SECRET_X" => "unrelated-caller-secret"
      },
      credentials: TimekeepingDemo::Credentials.generate,
      ports: { monolith: 3000, timekeeping: 3100, monolith_reference: 3002 },
      images: { monolith: "sha256:#{'a' * 64}", timekeeping: "sha256:#{'b' * 64}" }
    ).processes
    expect(specs).not_to be_empty

    url_keys = %w[TIMEKEEPING_BASE_URL MONOLITH_REFERENCE_URL MONOLITH_SNAPSHOT_URL TIMEKEEPING_PROJECTION_URL]
    specs.each do |spec|
      expect(spec.env).not_to have_key("TIMEKEEPING_TEST_HOOKS")
      expect(spec.env).not_to have_key("SECRET_X")
      expect(spec.env.values.join("\n")).not_to include("unrelated-caller-secret")
      spec.env.slice(*url_keys).each_value do |url|
        expect(URI.parse(url).host).to eq("127.0.0.1")
      end
      expect(spec.argv.join(" ")).not_to include("0.0.0.0")
    end
  end

  # PdfGeneration::BaseService gives Chrome a longer startup timeout under CI;
  # a demo monolith started without the caller's CI flag rendered with the
  # short local one, and a cold Chrome start failed send_invoice with a 500.
  it "passes the caller's CI flag and Chrome startup timeout to every monolith process and to no Timekeeping process" do
    pdf_env = { "CI" => "true", "FERRUM_PROCESS_TIMEOUT" => "45" }
    # A host Chrome path names a file the monolith image does not hold; the image ships its own Chrome.
    host_browser_env = { "FERRUM_BROWSER_PATH" => "/opt/chrome/chrome", "CHROME_PATH" => "/opt/chrome/chrome" }
    build = lambda do |extra|
      described_class.build(
        root: Rails.root.to_s,
        procfile: File.read(Rails.root.join("Procfile.timekeeping")),
        caller_env: {
          "PATH" => ENV.fetch("PATH", "/usr/bin"),
          "DB_USER" => "monolith_user",
          "TIMEKEEPING_DATABASE_URL" => "postgres://timekeeping_user@127.0.0.1:5432/timekeeping_development"
        }.merge(extra),
        credentials: TimekeepingDemo::Credentials.generate,
        ports: { monolith: 3000, timekeeping: 3100, monolith_reference: 3002 },
        images: { monolith: "sha256:#{'a' * 64}", timekeeping: "sha256:#{'b' * 64}" }
      ).processes
    end

    monolith, timekeeping = build.call(pdf_env.merge(host_browser_env)).partition { |spec| spec.app == :monolith }
    expect(monolith).not_to be_empty
    monolith.each do |spec|
      expect(spec.env).to include(pdf_env)
      expect(spec.env.keys & host_browser_env.keys).to eq([])
      expect(spec.argv & host_browser_env.keys).to eq([])
    end
    timekeeping.each { |spec| expect(spec.env.keys & pdf_env.keys).to eq([]) }
    build.call({}).each { |spec| expect(spec.env.keys & described_class::PDF_BROWSER_KEYS).to eq([]) }
  end

  it "keeps a caller environment holding both credentials and test hooks from crossing between the applications" do
    procfile = Rails.root.join("Procfile.timekeeping").read
    credentials = TimekeepingDemo::Credentials.generate
    # A variable, so the committed-secrets scan does not read a key-to-literal pair here.
    caller_private_key = "caller-supplied-private-key"
    caller_env = {
      "DATABASE_URL" => "postgres://monolith_user:monolith_pw@127.0.0.1:5432/miru_demo",
      "DB_USER" => "monolith_user",
      "DB_PASS" => "monolith_pw",
      "TIMEKEEPING_DATABASE_URL" => "postgres://timekeeping_user:tk_pw@127.0.0.1:5432/timekeeping_demo",
      "TIMEKEEPING_TEST_HOOKS" => "1",
      "TIMEKEEPING_TOKEN_PRIVATE_KEY" => caller_private_key,
      "SOME_UNRELATED_SECRET" => "must-not-leak"
    }

    specs = described_class.build(root: Rails.root.to_s, procfile:, caller_env:, credentials:,
                                  ports: { monolith: 3000, timekeeping: 3100, monolith_reference: 3002 },
                                  images: { monolith: "sha256:#{'a' * 64}", timekeeping: "sha256:#{'b' * 64}" }).processes
    timekeeping_specs = specs.select { |spec| spec.app == :timekeeping }
    monolith_specs = specs.select { |spec| spec.app == :monolith }
    expect(timekeeping_specs.map(&:name)).to contain_exactly("timekeeping_web", "timekeeping_relay")
    expect(monolith_specs.map(&:name)).to contain_exactly("monolith_web", "monolith_reference", "monolith_relay",
                                                          "monolith_invoice_operations")

    # "In the local demo each application reads these keys from its own process environment, and the two applications share no database credential."
    timekeeping_specs.each do |spec|
      expect(spec.env.keys).not_to include("DATABASE_URL", "DB_USER", "DB_PASS", "TIMEKEEPING_TOKEN_PRIVATE_KEY")
      expect(spec.env.values).not_to include("monolith_pw", caller_private_key, credentials.private_key_pem)
      expect(spec.env).not_to have_key("TIMEKEEPING_TEST_HOOKS")
      expect(spec.env).not_to have_key("SOME_UNRELATED_SECRET")
    end

    monolith_specs.each do |spec|
      # Set but empty, so a local .env loaded by dotenv cannot fill the Timekeeping credential in.
      expect(spec.env.fetch("TIMEKEEPING_DATABASE_URL")).to eq("")
      expect(spec.env.values).not_to include("tk_pw")
      expect(spec.env).not_to have_key("TIMEKEEPING_TEST_HOOKS")
      expect(spec.env).not_to have_key("SOME_UNRELATED_SECRET")
      # "`bin/timekeeping-demo` generates an ephemeral key pair and a random service token at runtime."
      expect(spec.env.fetch("TIMEKEEPING_TOKEN_PRIVATE_KEY")).to eq(credentials.private_key_pem)
    end
  end

  it "refuses a process table line that belongs to neither application or uses an unknown placeholder" do
    credentials = TimekeepingDemo::Credentials.generate
    caller_env = {
      "DB_USER" => "monolith_user",
      "TIMEKEEPING_DATABASE_URL" => "postgres://timekeeping_user@127.0.0.1:5432/timekeeping_demo"
    }
    base = Rails.root.join("Procfile.timekeeping").read

    # "The runtime therefore starts the monolith web app, the Timekeeping web app, the Timekeeping relay worker, the monolith relay worker and the invoice-operation worker, and nothing else."
    extra_worker = "#{base.chomp}\ndefault_worker: bundle exec rake solid_queue:start\n"
    unknown_placeholder = "#{base.chomp}\nmonolith_extra: bin/rails server -b 127.0.0.1 -p ${OTHER_PORT}\n"

    [extra_worker, unknown_placeholder].each do |procfile|
      expect do
        described_class.build(root: Rails.root.to_s, procfile:, caller_env:, credentials:,
                              ports: { monolith: 3000, timekeeping: 3100, monolith_reference: 3002 },
                              images: { monolith: "sha256:#{'a' * 64}", timekeeping: "sha256:#{'b' * 64}" })
      end.to raise_error(TimekeepingDemo::ConfigurationError)
    end
  end

  it "refuses to build when TIMEKEEPING_DATABASE_URL is missing instead of handing Timekeeping another credential" do
    procfile = Rails.root.join("Procfile.timekeeping").read
    credentials = TimekeepingDemo::Credentials.generate
    caller_env = { "DATABASE_URL" => "postgres://monolith_user:monolith_pw@127.0.0.1:5432/miru_demo" }

    # "In the local demo each application reads these keys from its own process environment, and the two applications share no database credential."
    expect do
      described_class.build(root: Rails.root.to_s, procfile:, caller_env:, credentials:,
                            ports: { monolith: 3000, timekeeping: 3100, monolith_reference: 3002 },
                            images: { monolith: "sha256:#{'a' * 64}", timekeeping: "sha256:#{'b' * 64}" })
    end.to raise_error(TimekeepingDemo::ConfigurationError, /TIMEKEEPING_DATABASE_URL/)
  end

  it "passes credential keys only through own_keys: no copied list names them and each app gets only its share" do
    credential_keys = TimekeepingDemo::Credentials::ENV_KEYS.values
    copied_lists = described_class::APPLICATIONS.values.flat_map { |settings| settings.values_at(:copied, :always_set) }

    # "Never add these keys to `TOOLCHAIN_KEYS` or to any `copied` or `always_set` list."
    expect((described_class::DOCKER_CLIENT_KEYS & credential_keys).empty?).to be(true)
    copied_lists.each { |list| expect((list & credential_keys).empty?).to be(true) }

    credentials = TimekeepingDemo::Credentials.generate
    caller_env = credentials.to_env.merge(
      "DB_USER" => "monolith_user",
      "TIMEKEEPING_DATABASE_URL" => "postgres://timekeeping_user@127.0.0.1:5432/timekeeping_demo"
    )
    specs = described_class.build(root: Rails.root.to_s, procfile: Rails.root.join("Procfile.timekeeping").read,
                                  caller_env:, credentials: TimekeepingDemo::Credentials.generate,
                                  ports: { monolith: 3000, timekeeping: 3100, monolith_reference: 3002 },
                                  images: { monolith: "sha256:#{'a' * 64}", timekeeping: "sha256:#{'b' * 64}" })
                           .processes
    private_key, public_key = TimekeepingDemo::Credentials::ENV_KEYS.values_at(:private_key_pem, :public_key_pem)

    # "Timekeeping gets the public key and the token, and never the private key."
    specs.each do |spec|
      forbidden = spec.app == :timekeeping ? private_key : public_key
      expect(spec.env.key?(forbidden)).to be(false)
      # Caller values never reach the apps; only the credentials handed to build do.
      credentials.to_env.each_value { |value| expect(spec.env.value?(value)).to be(false) }
    end
  end

  it "adds a requested read-only mount only to the containers of the application it names" do
    dotenv = TimekeepingDemo::RuntimePlan::Mount.new(app: :monolith, type: "bind", source: "/tmp/demo/.env.test.local",
                                                     target: "/rails/.env.test.local", read_only: true)
    plan = described_class.build(
      root: Rails.root.to_s,
      procfile: Rails.root.join("Procfile.timekeeping").read,
      caller_env: { "DB_USER" => "monolith_user",
                    "TIMEKEEPING_DATABASE_URL" => "postgres://timekeeping_user@127.0.0.1:5432/timekeeping_demo" },
      credentials: TimekeepingDemo::Credentials.generate,
      ports: { monolith: 3000, timekeeping: 3100, monolith_reference: 3002 },
      images: { monolith: "sha256:#{'a' * 64}", timekeeping: "sha256:#{'b' * 64}" },
      mounts: [dotenv]
    )
    mount = "type=bind,source=/tmp/demo/.env.test.local,target=/rails/.env.test.local,readonly"

    (plan.prepares + plan.processes).each do |spec|
      mounts = spec.argv.each_cons(2).filter_map { |flag, value| value if flag == "--mount" }
      expect(mounts.include?(mount)).to be(spec.app == :monolith)
    end
  end

  it "renders containers only for the applications it is given an image for" do
    plan = described_class.build(
      root: Rails.root.to_s,
      procfile: Rails.root.join("Procfile.timekeeping").read,
      caller_env: { "DB_USER" => "monolith_user",
                    "TIMEKEEPING_DATABASE_URL" => "postgres://timekeeping_user@127.0.0.1:5432/timekeeping_demo" },
      credentials: TimekeepingDemo::Credentials.generate,
      ports: { monolith: 3000, timekeeping: 3100, monolith_reference: 3002 },
      images: { timekeeping: "sha256:#{'b' * 64}" }
    )

    expect(plan.prepares.map(&:name)).to eq(["timekeeping_prepare"])
    expect(plan.processes.map(&:name)).to contain_exactly("timekeeping_web", "timekeeping_relay")
  end

  it "refuses a mount path holding a comma, which docker would read as a second mount option" do
    expect do
      described_class.build(
        root: "/srv/demo,readonly=false",
        procfile: Rails.root.join("Procfile.timekeeping").read,
        caller_env: { "DB_USER" => "monolith_user",
                      "TIMEKEEPING_DATABASE_URL" => "postgres://timekeeping_user@127.0.0.1:5432/timekeeping_demo" },
        credentials: TimekeepingDemo::Credentials.generate,
        ports: { monolith: 3000, timekeeping: 3100, monolith_reference: 3002 },
        images: { timekeeping: "sha256:#{'b' * 64}" }
      )
    end.to raise_error(TimekeepingDemo::ConfigurationError, /comma/)
  end
end
