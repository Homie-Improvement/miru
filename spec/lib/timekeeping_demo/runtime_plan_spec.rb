# frozen_string_literal: true

require "rails_helper"

RSpec.describe TimekeepingDemo::RuntimePlan, "demo Puma config and blank monolith database keys" do
  let(:demo_runtime_specs) do
    described_class.build(
      root: Rails.root.to_s,
      procfile: Rails.root.join("Procfile.timekeeping").read,
      caller_env: {
        "PATH" => ENV.fetch("PATH", "/usr/bin"),
        "TIMEKEEPING_DATABASE_URL" => "postgres://timekeeping_demo_user@127.0.0.1:5432/timekeeping_demo"
      },
      credentials: TimekeepingDemo::Credentials.generate,
      ports: { monolith: 3000, timekeeping: 3100 },
      login_user: "demo_login_user"
    )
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
      expect(spec.env.fetch_values("DATABASE_URL", "DB_USER", "DB_PASS", "TIMEKEEPING_DATABASE_URL"))
        .to eq(["", "", "", ""])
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
          ports: { monolith: 3000, timekeeping: 3100 },
          login_user: "demo_login_user"
        )
      end.to raise_error(TimekeepingDemo::ConfigurationError, /more than one user/)
    end
  end

  it "refuses when neither application names a database user, because both would connect as the login user" do
    expect do
      described_class.build(
        root: Rails.root.to_s,
        procfile: Rails.root.join("Procfile.timekeeping").read,
        caller_env: { "TIMEKEEPING_DATABASE_URL" => "postgres://127.0.0.1:5432/timekeeping_demo" },
        credentials: TimekeepingDemo::Credentials.generate,
        ports: { monolith: 3000, timekeeping: 3100 },
        login_user: "demo_login_user"
      )
    end.to raise_error(TimekeepingDemo::ConfigurationError, /own user/)
  end
end

RSpec.describe TimekeepingDemo::RuntimePlan do
  # "The runtime therefore starts the monolith web app, the Timekeeping web app, the Timekeeping relay worker,
  # the monolith relay worker and the invoice-operation worker, and nothing else."
  it "builds exactly the two web apps, both relay workers and the invoice-operation worker from Procfile.timekeeping" do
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
      ports: { monolith: 3000, timekeeping: 3100 }
    )

    expect(specs.map(&:name)).to contain_exactly(
      "monolith_web", "monolith_relay", "monolith_invoice_operations", "timekeeping_web", "timekeeping_relay"
    )
    expect(specs.map(&:name).uniq.size).to eq(5)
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
      ports: { monolith: 3000, timekeeping: 3100 }
    )
    monolith, timekeeping = specs.partition { |spec| spec.app == :monolith }

    expect(monolith.map(&:name)).to contain_exactly("monolith_web", "monolith_relay", "monolith_invoice_operations")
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
                              ports: { monolith: 3000, timekeeping: 3100 })
      end.to raise_error(TimekeepingDemo::ConfigurationError)
    end
  end

  it "runs Timekeeping processes from an absolute timekeeping directory with an absolute Gemfile and binds loopback only" do
    root = Rails.root.to_s
    specs = described_class.build(
      root:,
      procfile: File.read(Rails.root.join("Procfile.timekeeping")),
      caller_env: {
        "PATH" => ENV.fetch("PATH"),
        "HOME" => Dir.home,
        "DB_USER" => "monolith_demo",
        "TIMEKEEPING_DATABASE_URL" => "postgres://timekeeping_demo@127.0.0.1/timekeeping_demo"
      },
      credentials: TimekeepingDemo::Credentials.generate,
      ports: { monolith: 3000, timekeeping: 3100 }
    )

    specs.each do |spec|
      expect(Pathname.new(spec.chdir)).to be_absolute
      gemfile = spec.env.fetch("BUNDLE_GEMFILE")
      expect(Pathname.new(gemfile)).to be_absolute
      expect(File).to exist(gemfile)
      expect(spec.argv.join(" ")).not_to include("0.0.0.0")
    end

    specs.select { |spec| spec.app == :timekeeping }.each do |spec|
      expect(spec.chdir).to eq(File.join(root, "timekeeping"))
      expect(spec.env.fetch("BUNDLE_GEMFILE")).to eq(File.join(root, "timekeeping", "Gemfile"))
    end

    monolith_urls = specs.find { |spec| spec.name == "monolith_relay" }.env
    expect(monolith_urls.fetch("TIMEKEEPING_BASE_URL")).to eq("http://127.0.0.1:3100")
    timekeeping_env = specs.find { |spec| spec.name == "timekeeping_relay" }.env
    expect(timekeeping_env.fetch("MONOLITH_SNAPSHOT_URL")).to start_with("http://127.0.0.1:3000")
    expect(timekeeping_env.fetch("MONOLITH_REFERENCE_URL")).to start_with("http://127.0.0.1:3000")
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
      ports: { monolith: 3000, timekeeping: 3100 }
    )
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
  it "passes the caller's CI flag and PDF browser settings to every monolith process and to no Timekeeping process" do
    pdf_env = { "CI" => "true", "FERRUM_PROCESS_TIMEOUT" => "45", "FERRUM_BROWSER_PATH" => "/opt/chrome/chrome" }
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
        ports: { monolith: 3000, timekeeping: 3100 }
      )
    end

    monolith, timekeeping = build.call(pdf_env).partition { |spec| spec.app == :monolith }
    expect(monolith).not_to be_empty
    monolith.each { |spec| expect(spec.env).to include(pdf_env) }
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
                                  ports: { monolith: 3000, timekeeping: 3100 })
    timekeeping_specs = specs.select { |spec| spec.app == :timekeeping }
    monolith_specs = specs.select { |spec| spec.app == :monolith }
    expect(timekeeping_specs.map(&:name)).to contain_exactly("timekeeping_web", "timekeeping_relay")
    expect(monolith_specs.map(&:name)).to contain_exactly("monolith_web", "monolith_relay", "monolith_invoice_operations")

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
                              ports: { monolith: 3000, timekeeping: 3100 })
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
                            ports: { monolith: 3000, timekeeping: 3100 })
    end.to raise_error(TimekeepingDemo::ConfigurationError, /TIMEKEEPING_DATABASE_URL/)
  end

  it "passes credential keys only through own_keys: no copied list names them and each app gets only its share" do
    credential_keys = TimekeepingDemo::Credentials::ENV_KEYS.values
    copied_lists = described_class::APPLICATIONS.values.flat_map { |settings| settings.values_at(:copied, :always_set) }

    # "Never add these keys to `TOOLCHAIN_KEYS` or to any `copied` or `always_set` list."
    expect((described_class::TOOLCHAIN_KEYS & credential_keys).empty?).to be(true)
    copied_lists.each { |list| expect((list & credential_keys).empty?).to be(true) }

    credentials = TimekeepingDemo::Credentials.generate
    caller_env = credentials.to_env.merge(
      "DB_USER" => "monolith_user",
      "TIMEKEEPING_DATABASE_URL" => "postgres://timekeeping_user@127.0.0.1:5432/timekeeping_demo"
    )
    specs = described_class.build(root: Rails.root.to_s, procfile: Rails.root.join("Procfile.timekeeping").read,
                                  caller_env:, credentials: TimekeepingDemo::Credentials.generate,
                                  ports: { monolith: 3000, timekeeping: 3100 })
    private_key, public_key = TimekeepingDemo::Credentials::ENV_KEYS.values_at(:private_key_pem, :public_key_pem)

    # "Timekeeping gets the public key and the token, and never the private key."
    specs.each do |spec|
      forbidden = spec.app == :timekeeping ? private_key : public_key
      expect(spec.env.key?(forbidden)).to be(false)
      # Caller values never reach the apps; only the credentials handed to build do.
      credentials.to_env.each_value { |value| expect(spec.env.value?(value)).to be(false) }
    end
  end
end
