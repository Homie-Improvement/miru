# frozen_string_literal: true

require "fileutils"
require "json"
require "uri"

module TimekeepingDemo
  # The `bin/timekeeping-demo` command. `up` takes the caller's complete
  # credential set or makes a fresh one, plans the processes from
  # Procfile.timekeeping, prepares both databases, records the running
  # versions and hands the processes to the supervisor. `regression` runs the
  # regression specs in every ownership state through TimekeepingDemo::Regression.
  # `up monolith` or `up timekeeping` starts one application alone, so each
  # can be stopped and started again while the other keeps running (AC4).
  # `proof` runs every section 13 row through TimekeepingDemo::Proof.
  module CLI
    EX_OK = 0
    EX_FAILURE = 1
    EX_USAGE = 64
    EX_CONFIG = 78

    PROCFILE = "Procfile.timekeeping"
    DEFAULT_STATE_DIR = "tmp/timekeeping-demo"
    VERSIONS_FILE = "versions.json"
    # The names `up` accepts for starting one application alone. bin/timekeeping-demo
    # loads this file without Rails, so ActiveSupport's index_by is not available.
    APPLICATIONS = RuntimePlan::APPLICATIONS.keys.to_h { |app| [app.to_s, app] }.freeze # rubocop:disable Rails/IndexBy
    PROCESS_GROUPS_FILE = "process_groups"
    DEFAULT_PORTS = { monolith: 3000, timekeeping: 3100 }.freeze
    PORT_KEYS = { monolith: "MONOLITH_PORT", timekeeping: "TIMEKEEPING_PORT" }.freeze
    USAGE = "usage: bin/timekeeping-demo up [monolith|timekeeping]|regression|proof"
    TEST_DATABASE_SUFFIX = "_test"
    RAILS_ENV_KEY = "RAILS_ENV"
    TEST_RAILS_ENV = "test"
    # Ctrl-C in the terminal, or a TERM from whoever started the demo.
    STOP_SIGNALS = %w[INT TERM].freeze

    module_function

    # Answers the process exit status. A relative state_dir is read from root.
    # Without a supervisor, the default one records every process group it
    # starts in state_dir's PROCESS_GROUPS_FILE, so a caller can still find and
    # stop the applications after this launcher itself was killed.
    # `regression` is dispatched before any supervisor is built, so it never
    # creates state_dir; without a regression_runner it spawns rspec from root.
    def run(argv, root:, supervisor: nil, state_dir: DEFAULT_STATE_DIR, caller_env: ENV.to_h,
            regression_runner: nil, proof_runner: nil)
      case argv
      in ["regression"]
        regression(root:, caller_env:, runner: regression_runner)
      in ["proof"]
        proof(root:, caller_env:, runner: proof_runner)
      in ["up"]
        start(root:, supervisor:, state_dir:, caller_env:, app: nil)
      in ["up", String => name] if APPLICATIONS.key?(name)
        start(root:, supervisor:, state_dir:, caller_env:, app: APPLICATIONS.fetch(name))
      else
        usage_error
      end
    end

    def start(root:, supervisor:, state_dir:, caller_env:, app:)
      state_dir = File.expand_path(state_dir, root)
      supervisor ||= default_supervisor(state_dir)
      up(root:, supervisor:, state_dir:, caller_env:, app:)
    rescue ConfigurationError, Supervisor::ProcessFailed, VersionRecord::GitError => e
      warn "timekeeping-demo: #{e.message}"
      e.is_a?(ConfigurationError) ? EX_CONFIG : EX_FAILURE
    end

    # A caller that holds a complete credential set, such as a test that must
    # authenticate to the started apps, gets it used; any other set is
    # replaced whole, so supplied and generated values are never mixed.
    #
    # With an app, only that application's processes start and only its own
    # version is recorded, in a file of its own, so two launchers, one per
    # application, never overwrite each other's record. Both launchers must
    # be given the same credentials and ports.
    def up(root:, supervisor:, state_dir:, caller_env:, app: nil)
      credentials = Credentials.from_env(caller_env) || Credentials.generate
      specs = RuntimePlan.build(root:, procfile: File.read(File.join(root, PROCFILE)), caller_env:,
                                credentials:, ports: ports(caller_env))
                         .select { |spec| app.nil? || spec.app == app }
      supervisor.prepare(specs)
      record = VersionRecord.capture(root:)
      write_versions(state_dir, app ? record.slice(app.to_s) : record, file: versions_file(app))
      supervisor.run(specs, stop_signals: STOP_SIGNALS)
      EX_OK
    end

    # versions.json for the whole runtime; versions-<app>.json for one
    # application started alone.
    def versions_file(app)
      app ? "versions-#{app}.json" : VERSIONS_FILE
    end

    def proof(root:, caller_env:, runner:)
      Proof.run(runner: runner || default_proof_runner(root:, caller_env:),
                exists: ->(app, path) { File.exist?(File.join(application_directory(root, app), path)) })
    rescue ConfigurationError => e
      warn "timekeeping-demo: #{e.message}"
      EX_CONFIG
    end

    def regression(root:, caller_env:, runner:)
      Regression.run(runner: runner || default_regression_runner(root:, caller_env:))
    rescue ConfigurationError => e
      warn "timekeeping-demo: #{e.message}"
      EX_CONFIG
    end

    # Active Record reads the database from the URL path and lets a `database`
    # query parameter override it; libpq reads a `dbname` parameter. Each name
    # any of them could open must end in _test.
    def require_test_database_url!(url, key: RuntimePlan::MONOLITH_DATABASE_URL)
      return if url.strip.empty?

      uri = URI.parse(url)
      query = URI.decode_www_form(uri.query.to_s).to_h
      names = [URI.decode_www_form_component(uri.path.to_s.delete_prefix("/")), query["dbname"], query["database"]]
      unsafe = names.compact.reject { |name| name.empty? || name.end_with?(TEST_DATABASE_SUFFIX) }
      return if unsafe.empty?

      raise ConfigurationError, "#{key} names #{unsafe.join(', ')}; " \
                                "the regression specs empty their database, so it must end in #{TEST_DATABASE_SUFFIX}"
    rescue URI::InvalidURIError, ArgumentError
      raise ConfigurationError, "#{key} is not a valid database URL"
    end

    # The child's values win over the caller's; a nil value makes system drop
    # an inherited key. The argv array is passed as separate arguments, so no
    # shell ever reads a spec path. The result is system's own: true, false,
    # or nil when rspec could not start or was killed.
    #
    # Every child empties its database at suite start, so a caller
    # DATABASE_URL must name a _test database, checked here before any child
    # can start. Without one, config/database.yml picks the database from the
    # Rails environment, so the child always runs in test, whatever the caller
    # set. The URL key is then set to "" (which config/application.rb reads as
    # unset) so that dotenv cannot fill it from a local .env.
    def default_regression_runner(root:, caller_env:)
      database_url = caller_env.fetch(RuntimePlan::MONOLITH_DATABASE_URL, "")
      require_test_database_url!(database_url)
      child_caller_env = caller_env.merge(RuntimePlan::MONOLITH_DATABASE_URL => database_url,
                                          RAILS_ENV_KEY => TEST_RAILS_ENV)
      lambda do |env:, argv:|
        system(child_caller_env.merge(env), "bundle", "exec", "rspec", *argv, chdir: root)
      end
    end

    # Like the regression runner, but each run goes to its application's own
    # directory and bundle, and both database URLs are checked first, because
    # the live specs and the Timekeeping contract specs empty the databases
    # they are given. Timekeeping has no default database, so its URL must
    # be set. The child's values win over the caller's. argv is the command
    # after `bundle exec`: rspec, or a run's setup command.
    def default_proof_runner(root:, caller_env:)
      database_url = caller_env.fetch(RuntimePlan::MONOLITH_DATABASE_URL, "")
      require_test_database_url!(database_url)
      timekeeping_url = caller_env.fetch(RuntimePlan::TIMEKEEPING_DATABASE_URL, "")
      if timekeeping_url.strip.empty?
        raise ConfigurationError, "#{RuntimePlan::TIMEKEEPING_DATABASE_URL} must name the Timekeeping test database"
      end

      require_test_database_url!(timekeeping_url, key: RuntimePlan::TIMEKEEPING_DATABASE_URL)
      base_env = caller_env.merge(RuntimePlan::MONOLITH_DATABASE_URL => database_url, RAILS_ENV_KEY => TEST_RAILS_ENV)
      lambda do |run, env:, argv:|
        directory = application_directory(root, run.app)
        child_env = base_env.merge(env, "BUNDLE_GEMFILE" => File.join(directory, "Gemfile"))
        with_unbundled_env { system(child_env, "bundle", "exec", *argv, chdir: directory) }
      end
    end

    def application_directory(root, app)
      File.expand_path(RuntimePlan::APPLICATIONS.fetch(app).fetch(:directory), root)
    end

    # A launcher run under `bundle exec` must not hand its own Bundler setup
    # to a child that runs from another bundle.
    def with_unbundled_env(&)
      defined?(Bundler) ? Bundler.with_unbundled_env(&) : yield
    end

    def default_supervisor(state_dir)
      FileUtils.mkdir_p(state_dir)
      Supervisor.new(groups_path: File.join(state_dir, PROCESS_GROUPS_FILE))
    end

    def ports(caller_env)
      DEFAULT_PORTS.to_h do |app, default|
        value = caller_env.fetch(PORT_KEYS.fetch(app), default.to_s)
        port = Integer(value, 10, exception: false)
        raise ConfigurationError, "#{PORT_KEYS.fetch(app)} must be a port number" unless port&.between?(1, 65_535)

        [app, port]
      end
    end

    # The record names only commits, trees and digests, never a key or URL.
    def write_versions(state_dir, record, file: VERSIONS_FILE)
      FileUtils.mkdir_p(state_dir)
      File.write(File.join(state_dir, file), "#{JSON.pretty_generate(record)}\n")
    end

    def usage_error
      warn USAGE
      EX_USAGE
    end
  end
end
