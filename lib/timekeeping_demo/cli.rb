# frozen_string_literal: true

require "fileutils"
require "json"
require "uri"

module TimekeepingDemo
  # The `bin/timekeeping-demo` command. `up` takes the caller's complete
  # credential set or makes a fresh one, builds each application's image,
  # plans its containers from Procfile.timekeeping, prepares both databases,
  # records the running versions and image IDs and hands the containers to
  # the supervisor. `regression` runs the
  # regression specs in every ownership state through TimekeepingDemo::Regression.
  # `up monolith` or `up timekeeping` starts one application alone, so each
  # can be stopped and started again while the other keeps running (AC4).
  # `proof` runs every section 13 row through TimekeepingDemo::Proof, and
  # `proof <row id>`, such as `proof AC4`, runs only that row. `build` builds
  # both applications' images through TimekeepingDemo::ImageBuilder and
  # prints each image ID, so CI can build them before any spec starts.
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
    CONTAINERS_FILE = "containers"
    # One lock file per application in the state directory. Container names
    # are fixed, so a second live launcher of the same application would
    # remove the first one's containers; the kernel drops the lock when a
    # launcher dies, so a killed launcher never blocks the next one.
    LOCK_SUFFIX = ".lock"
    # A dotenv file to mount, read-only, into every monolith container, for a
    # caller (such as the database isolation live spec) that must show a
    # conflicting local .env changes nothing. Unset, nothing is mounted.
    DOTENV_FILE_KEY = "TIMEKEEPING_DEMO_DOTENV_FILE"
    MONOLITH_DOTENV_TARGET = "/rails/.env.test.local"
    # Host directories bind-mounted into an application's containers. A bind
    # mount needs its source to exist, and made by the launcher it stays owned
    # by the host user, who can then delete what a container leaves there,
    # such as the relay pause file.
    HOST_DIRECTORIES = { timekeeping: ["timekeeping/tmp"] }.freeze
    DEFAULT_PORTS = { monolith: 3000, timekeeping: 3100 }.freeze
    PORT_KEYS = { monolith: "MONOLITH_PORT", timekeeping: "TIMEKEEPING_PORT" }.freeze
    USAGE = "usage: bin/timekeeping-demo up [monolith|timekeeping]|build|regression|proof [<row id>]"
    TEST_DATABASE_SUFFIX = "_test"
    RAILS_ENV_KEY = "RAILS_ENV"
    TEST_RAILS_ENV = "test"
    # Ctrl-C in the terminal, or a TERM from whoever started the demo.
    STOP_SIGNALS = %w[INT TERM].freeze

    module_function

    # Answers the process exit status. A relative state_dir is read from root.
    # Without a supervisor, the default one records every container it starts
    # in state_dir's CONTAINERS_FILE, so a caller can still find and stop the
    # applications after this launcher itself was killed. Without an
    # image_builder, `up` builds the images with docker from root.
    # `regression` is dispatched before any supervisor is built, so it never
    # creates state_dir; without a regression_runner it spawns rspec from root.
    def run(argv, root:, supervisor: nil, image_builder: nil, state_dir: DEFAULT_STATE_DIR, caller_env: ENV.to_h,
            regression_runner: nil, proof_runner: nil)
      case argv
      in ["regression"]
        regression(root:, caller_env:, runner: regression_runner)
      in ["proof"]
        proof(root:, caller_env:, runner: proof_runner)
      in ["proof", String => id] if Proof.find_row(id)
        proof(root:, caller_env:, runner: proof_runner, rows: [Proof.find_row(id)])
      in ["build"]
        build(root:, image_builder:, caller_env:)
      in ["up"]
        start(root:, supervisor:, image_builder:, state_dir:, caller_env:, app: nil)
      in ["up", String => name] if APPLICATIONS.key?(name)
        start(root:, supervisor:, image_builder:, state_dir:, caller_env:, app: APPLICATIONS.fetch(name))
      else
        usage_error
      end
    end

    def start(root:, supervisor:, image_builder:, state_dir:, caller_env:, app:)
      state_dir = File.expand_path(state_dir, root)
      apps = app ? [app] : APPLICATIONS.values
      docker_env = RuntimePlan.docker_client_env(caller_env)
      with_application_locks(state_dir, apps) do
        supervisor ||= default_supervisor(state_dir, docker_env)
        image_builder ||= ImageBuilder.new(root:, docker_env:)
        up(root:, supervisor:, image_builder:, state_dir:, caller_env:, app:)
      end
    rescue ConfigurationError, Supervisor::ProcessFailed, VersionRecord::GitError, ImageBuilder::BuildFailed => e
      warn "timekeeping-demo: #{e.message}"
      e.is_a?(ConfigurationError) ? EX_CONFIG : EX_FAILURE
    end

    # A caller that holds a complete credential set, such as a test that must
    # authenticate to the started apps, gets it used; any other set is
    # replaced whole, so supplied and generated values are never mixed.
    #
    # The database users are checked before any image is built, so a refused
    # launch builds, prepares and starts nothing. Each image is built and
    # resolved to its ID once; every container of that application, prepare
    # included, starts by that ID, and the same ID is recorded.
    #
    # With an app, only that application's image is built, only its
    # containers start and only its own version is recorded, in a file of its
    # own, so two launchers, one per application, never overwrite each other's
    # record. Both launchers must be given the same credentials and ports.
    def up(root:, supervisor:, image_builder:, state_dir:, caller_env:, app: nil)
      RuntimePlan.ensure_separate_database_users!(caller_env)
      credentials = Credentials.from_env(caller_env) || Credentials.generate
      apps = app ? [app] : APPLICATIONS.values
      images = apps.to_h { |name| [name, image_builder.build(name)] } # rubocop:disable Rails/IndexWith
      plan = RuntimePlan.build(root:, procfile: File.read(File.join(root, PROCFILE)), caller_env:,
                               credentials:, ports: ports(caller_env), images:, mounts: dotenv_mounts(root, caller_env))
      make_host_directories(root, apps)
      supervisor.prepare(plan.prepares, stop_signals: STOP_SIGNALS)
      record = VersionRecord.capture(root:, images:)
      write_versions(state_dir, app ? record.slice(app.to_s) : record, file: versions_file(app))
      supervisor.run(plan.processes, stop_signals: STOP_SIGNALS)
      EX_OK
    end

    # Holds an exclusive lock on each application's lock file while the block
    # runs, or raises ConfigurationError when another live launcher holds one.
    def with_application_locks(state_dir, apps)
      FileUtils.mkdir_p(state_dir)
      locks = []
      apps.each { |app| locks << lock_application(state_dir, app) }
      yield
    ensure
      locks&.each(&:close)
    end

    def lock_application(state_dir, app)
      lock = File.open(File.join(state_dir, "#{app}#{LOCK_SUFFIX}"), File::RDWR | File::CREAT, 0o644)
      return lock if lock.flock(File::LOCK_EX | File::LOCK_NB)

      lock.close
      raise ConfigurationError, "another launcher is running #{app}; stop it before starting #{app} again"
    end

    def dotenv_mounts(root, caller_env)
      path = caller_env.fetch(DOTENV_FILE_KEY, "")
      return [] if path.strip.empty?

      [RuntimePlan::Mount.new(app: :monolith, type: "bind", source: File.expand_path(path, root),
                              target: MONOLITH_DOTENV_TARGET, read_only: true)]
    end

    def make_host_directories(root, apps)
      apps.flat_map { |app| HOST_DIRECTORIES.fetch(app, []) }
          .each { |directory| FileUtils.mkdir_p(File.join(root, directory)) }
    end

    # versions.json for the whole runtime; versions-<app>.json for one
    # application started alone.
    def versions_file(app)
      app ? "versions-#{app}.json" : VERSIONS_FILE
    end

    def proof(root:, caller_env:, runner:, rows: Proof::ROWS)
      Proof.run(runner: runner || default_proof_runner(root:, caller_env:), rows:,
                exists: ->(app, path) { File.exist?(File.join(application_directory(root, app), path)) })
    rescue ConfigurationError => e
      warn "timekeeping-demo: #{e.message}"
      EX_CONFIG
    end

    # Builds each application's image with the same dockerfile, target and tag
    # that `up` builds, so a later `up` finds them in the build cache. Prints
    # "<app> <image id>" per application and stops at the first failed build.
    def build(root:, image_builder:, caller_env:)
      image_builder ||= ImageBuilder.new(root:, docker_env: RuntimePlan.docker_client_env(caller_env))
      APPLICATIONS.each_value { |app| $stdout.puts "#{app} #{image_builder.build(app)}" }
      EX_OK
    rescue ImageBuilder::BuildFailed => e
      warn "timekeeping-demo: #{e.message}"
      EX_FAILURE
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

    def default_supervisor(state_dir, docker_env)
      FileUtils.mkdir_p(state_dir)
      Supervisor.new(containers_path: File.join(state_dir, CONTAINERS_FILE), docker: Supervisor.docker_client(docker_env))
    end

    def ports(caller_env)
      DEFAULT_PORTS.to_h do |app, default|
        value = caller_env.fetch(PORT_KEYS.fetch(app), default.to_s)
        port = Integer(value, 10, exception: false)
        raise ConfigurationError, "#{PORT_KEYS.fetch(app)} must be a port number" unless port&.between?(1, 65_535)

        [app, port]
      end
    end

    # The record names only commits, trees, digests and image IDs, never a key
    # or URL.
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
