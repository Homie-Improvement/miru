# frozen_string_literal: true

require "shellwords"
require "uri"

module TimekeepingDemo
  # Turns Procfile.timekeeping into the containers of the local demo runtime:
  # one `bin/rails db:prepare` container per application and one container per
  # Procfile line, each started with `docker run` from that application's
  # resolved image ID. Nothing here starts a process or reads the real
  # environment, so every rule about which keys reach which application can be
  # tested directly.
  module RuntimePlan
    PROCFILE_LINE = /\A(?<name>[a-z][a-z0-9_]*):\s*(?<command>\S.*)\z/
    PLACEHOLDER = /\$\{(?<key>[^}]*)\}/

    # Every container of the demo is named with this prefix, so the launcher
    # and the test harnesses can find and remove exactly the demo's own.
    CONTAINER_PREFIX = "timekeeping-demo-"
    # Host networking keeps each application on the 127.0.0.1 address it binds
    # to, so no port is published and the loopback URL rules still hold.
    DOCKER_RUN = %w[docker run --rm --network host --name].freeze
    PREPARE_COMMAND = %w[bin/rails db:prepare].freeze
    PREPARE_SUFFIX = "_prepare"
    # What the docker client program needs to find and reach the Docker
    # daemon. They stay in the client's own environment and are never
    # forwarded, so no host path or Ruby setting reaches a container.
    DOCKER_CLIENT_KEYS = %w[PATH HOME DOCKER_HOST DOCKER_CONFIG DOCKER_CONTEXT DOCKER_TLS_VERIFY DOCKER_CERT_PATH
                            XDG_RUNTIME_DIR].freeze
    DEFAULT_RAILS_ENV = "development"
    LOOPBACK = "127.0.0.1"

    TIMEKEEPING_DATABASE_URL = "TIMEKEEPING_DATABASE_URL"
    MONOLITH_DATABASE_URL = "DATABASE_URL"
    MONOLITH_DATABASE_USER = "DB_USER"
    URL_USER_PARAMETERS = %w[user username].freeze
    # libpq falls back to these when config/database.yml leaves the user or
    # host blank, and reads an empty value as unset. PGSERVICE cannot be
    # blanked (libpq looks up a service named "" and refuses to connect), so
    # the service files point at a path with no service in it instead: a
    # PGSERVICE from a local .env then fails to connect rather than choosing
    # an unchecked user.
    LIBPQ_BLANKED_KEYS = %w[PGUSER PGPASSWORD PGHOST].freeze
    LIBPQ_SERVICE_FILE_KEYS = %w[PGSERVICEFILE PGSYSCONFDIR].freeze
    # What the monolith's PDF rendering (PdfGeneration::BaseService) reads to
    # decide how long Chrome may take to start: CI gives it the longer startup
    # timeout a CI runner needs. Without them the demo monolith renders with
    # the short local timeout while the caller runs as CI, and a cold Chrome
    # start fails a send or download with a 500. The browser path keys are not
    # passed: they name host paths, and the monolith image ships its own Chrome.
    PDF_BROWSER_KEYS = %w[CI FERRUM_PROCESS_TIMEOUT].freeze
    # How many web processes and threads per process the monolith runs
    # (config/puma_timekeeping_demo.rb). A caller passes the shipped values
    # (render.yaml) to run the demo at the capacity production has.
    WEB_CAPACITY_KEYS = %w[WEB_CONCURRENCY RAILS_MAX_THREADS].freeze
    # The Procfile placeholder for each port the caller chooses.
    PORT_PLACEHOLDERS = {
      monolith: "MONOLITH_PORT",
      timekeeping: "TIMEKEEPING_PORT",
      monolith_reference: "MONOLITH_REFERENCE_PORT"
    }.freeze

    # directory: relative to the checkout root.
    # copied: caller keys passed on only when the caller sets them.
    # always_set: caller keys passed on, or set to "" when the caller has none.
    # blanked: keys always set to "", whatever the caller holds.
    # no_service_files: libpq service-file keys pointed at File::NULL.
    #   The monolith loads dotenv-rails, which fills only absent keys, so a set
    #   key keeps a local .env from adding a database credential after the
    #   check in this module. Timekeeping loads no .env.
    # required: caller keys the application cannot start without.
    # mounts: what every container of the application mounts. A bind source
    #   is relative to the checkout root.
    #   The monolith keeps uploaded files in named volumes, so stopping or
    #   rebuilding a container does not delete files its database still
    #   points at. config/storage.yml keeps them under storage in development
    #   and under tmp/storage in test, so each of those has its own volume. Timekeeping shares its tmp directory with the host, because
    #   its test hooks (Timekeeping::TestHooks) pass the relay pause from the
    #   web container to the relay container through files there.
    APPLICATIONS = {
      monolith: {
        directory: ".",
        copied: ["DB_HOST", "DB_POOL", *PDF_BROWSER_KEYS, *WEB_CAPACITY_KEYS],
        always_set: [MONOLITH_DATABASE_URL, MONOLITH_DATABASE_USER, "DB_PASS"],
        blanked: [TIMEKEEPING_DATABASE_URL, *LIBPQ_BLANKED_KEYS],
        no_service_files: LIBPQ_SERVICE_FILE_KEYS,
        required: [],
        mounts: [{ type: "volume", source: "timekeeping-demo-monolith-storage", target: "/rails/storage" },
                 { type: "volume", source: "timekeeping-demo-monolith-test-storage", target: "/rails/tmp/storage" }]
      },
      timekeeping: {
        directory: "timekeeping",
        copied: [],
        always_set: [],
        blanked: [],
        no_service_files: [],
        required: [TIMEKEEPING_DATABASE_URL],
        mounts: [{ type: "bind", source: "timekeeping/tmp", target: "/app/timekeeping/tmp" }]
      }
    }.freeze

    # The Credentials values each application receives (section 11.2). The
    # monolith signs user tokens; Timekeeping only verifies them, so it never
    # holds the private key.
    CREDENTIALS_OF = {
      monolith: %i[private_key_pem service_token],
      timekeeping: %i[public_key_pem service_token]
    }.freeze

    # prepares: one db:prepare container per application.
    # processes: one container per Procfile line.
    Plan = Data.define(:prepares, :processes)

    # A mount for every container of one application. type is "bind" or
    # "volume"; a bind source is a host path, a volume source a volume name.
    Mount = Data.define(:app, :type, :source, :target, :read_only) do
      def initialize(app:, type:, source:, target:, read_only: false)
        super
      end

      # docker splits a --mount value on commas, so a comma in a part would
      # change what is mounted.
      def to_argument
        parts = [type, source, target]
        raise ConfigurationError, "A container mount path must not contain a comma" if parts.any? { |part| part.include?(",") }

        ["--mount", ["type=#{type}", "source=#{source}", "target=#{target}", *("readonly" if read_only)].join(",")]
      end
    end

    module_function

    # Answers a Plan, or raises ConfigurationError. images maps each
    # application to start to its resolved image ID; an application with no
    # image gets no container. mounts adds Mounts to the containers of the
    # application each one names.
    def build(root:, procfile:, caller_env:, credentials:, ports:, images:, mounts: [])
      ensure_separate_database_users!(caller_env)
      placeholders = PORT_PLACEHOLDERS.to_h { |port, key| [key, ports.fetch(port).to_s] }
      commands = procfile_entries(procfile).map do |name, command|
        [name, application_of(name), arguments(command, placeholders)]
      end
      client_env = docker_client_env(caller_env)
      runs = APPLICATIONS.slice(*images.keys).to_h do |app, _settings|
        [app, { image: images.fetch(app), client_env:,
                container_env: environment(app, caller_env, credentials, ports),
                mount_arguments: mount_arguments(app, root, mounts) }]
      end

      Plan.new(
        prepares: runs.map { |app, run| container_spec("#{app}#{PREPARE_SUFFIX}", app, PREPARE_COMMAND, run) },
        processes: commands.filter_map do |name, app, command|
          container_spec(name, app, command, runs.fetch(app)) if runs.key?(app)
        end
      )
    end

    # The environment every docker client of one launch runs with: build,
    # inspect, run, stop and remove all reach the same Docker daemon.
    def docker_client_env(caller_env)
      caller_env.slice(*DOCKER_CLIENT_KEYS)
    end

    # The value of every container key travels in the docker client's
    # environment and only its name is on the command line, where any local
    # user could read it.
    def container_spec(name, app, command, run)
      container = "#{CONTAINER_PREFIX}#{name}"
      forwarded = run.fetch(:container_env).keys.flat_map { |key| ["-e", key] }
      argv = [*DOCKER_RUN, container, *forwarded, *run.fetch(:mount_arguments), run.fetch(:image), *command]
      ProcessSpec.new(name:, app:, container:, argv:, env: run.fetch(:client_env).merge(run.fetch(:container_env)))
    end

    def mount_arguments(app, root, extra_mounts)
      built_in = APPLICATIONS.fetch(app).fetch(:mounts).map do |mount|
        source = mount.fetch(:type) == "bind" ? File.expand_path(mount.fetch(:source), root) : mount.fetch(:source)
        Mount.new(app:, type: mount.fetch(:type), source:, target: mount.fetch(:target))
      end
      (built_in + extra_mounts.select { |mount| mount.app == app }).flat_map(&:to_argument)
    end

    def procfile_entries(procfile)
      entries = procfile.each_line.map(&:strip).reject { |line| line.empty? || line.start_with?("#") }.map do |line|
        match = PROCFILE_LINE.match(line)
        raise ConfigurationError, "Procfile line is not `name: command`: #{line}" unless match

        [match[:name], match[:command]]
      end
      duplicates = entries.map(&:first).tally.select { |_name, count| count > 1 }.keys
      raise ConfigurationError, "Procfile names a process twice: #{duplicates.join(', ')}" if duplicates.any?

      entries
    end

    def application_of(name)
      app = APPLICATIONS.keys.find { |candidate| name.start_with?("#{candidate}_") }
      return app if app

      raise ConfigurationError,
            "Process #{name} must start with the application it belongs to: #{APPLICATIONS.keys.join('_ or ')}_"
    end

    def arguments(command, placeholders)
      Shellwords.split(command).map do |argument|
        argument.gsub(PLACEHOLDER) do
          key = Regexp.last_match[:key]
          placeholders.fetch(key) do
            raise ConfigurationError, "Unknown placeholder ${#{key}}; only #{placeholders.keys.join(', ')} are set"
          end
        end
      end
    end

    # The keys forwarded into the application's containers, with their
    # values. A blanked key is set to "" rather than left out, because docker
    # forwards nothing for `-e KEY` when KEY is absent, and the image's own
    # ENV or a dotenv file would then fill it.
    def environment(app, caller_env, credentials, ports)
      settings = APPLICATIONS.fetch(app)
      env = caller_env.slice(*settings.fetch(:copied))
      settings.fetch(:always_set).each { |key| env[key] = caller_env.fetch(key, "") }
      settings.fetch(:blanked).each { |key| env[key] = "" }
      settings.fetch(:no_service_files).each { |key| env[key] = File::NULL }
      env.merge("RAILS_ENV" => caller_env.fetch("RAILS_ENV", DEFAULT_RAILS_ENV))
         .merge(own_keys(app, caller_env, credentials, ports))
    end

    # The section 11.2 keys each application reads, and nothing the other
    # application holds: the private key never reaches Timekeeping.
    def own_keys(app, caller_env, credentials, ports)
      monolith_url = "http://#{LOOPBACK}:#{ports.fetch(:monolith)}"
      credential_env = credentials.to_env.slice(*Credentials::ENV_KEYS.values_at(*CREDENTIALS_OF.fetch(app)))
      case app
      when :monolith
        credential_env.merge(
          "TIMEKEEPING_BASE_URL" => "http://#{LOOPBACK}:#{ports.fetch(:timekeeping)}",
          "TIMEKEEPING_PROJECTION_URL" => monolith_url
        )
      when :timekeeping
        credential_env.merge(
          TIMEKEEPING_DATABASE_URL => caller_env.fetch(TIMEKEEPING_DATABASE_URL),
          # Reference reads go to the monolith's own reference listener, so a
          # write that holds a web thread while it waits on Timekeeping never
          # stops the reference read that write needs.
          "MONOLITH_REFERENCE_URL" => "http://#{LOOPBACK}:#{ports.fetch(:monolith_reference)}",
          "MONOLITH_SNAPSHOT_URL" => monolith_url
        )
      end
    end

    # Inside a container libpq falls back to the image's own user (rails in
    # the monolith image, root in the Timekeeping image), not to anything the
    # host could check, so each application must name its user. Messages name
    # keys only: a database URL can hold a password. Answers nil.
    def ensure_separate_database_users!(caller_env)
      APPLICATIONS.each_value do |settings|
        settings.fetch(:required).each do |key|
          raise ConfigurationError, "#{key} must be set: the demo has no other database to give" if blank?(caller_env[key])
        end
      end

      monolith_user = monolith_database_user(caller_env)
      unless monolith_user
        raise ConfigurationError,
              "#{MONOLITH_DATABASE_USER} or a user in #{MONOLITH_DATABASE_URL} must name the monolith's database user"
      end
      timekeeping_user = url_user(caller_env.fetch(TIMEKEEPING_DATABASE_URL))
      raise ConfigurationError, "#{TIMEKEEPING_DATABASE_URL} must name Timekeeping's database user" unless timekeeping_user
      return if timekeeping_user != monolith_user

      raise ConfigurationError,
            "#{TIMEKEEPING_DATABASE_URL} connects as the monolith's database user; give Timekeeping its own user"
    end

    # The user config/database.yml connects as: the user in DATABASE_URL when
    # it names one, otherwise DB_USER; nil when neither names one.
    def monolith_database_user(caller_env)
      url = caller_env[MONOLITH_DATABASE_URL]
      from_url = url_user(url) unless blank?(url)
      from_url || caller_env[MONOLITH_DATABASE_USER].then { |user| blank?(user) ? nil : user }
    end

    # A database URL may name its user before the host or in a `user` or
    # `username` query parameter. libpq and Active Record disagree on which
    # one wins when there are several, so a URL that names more than one user
    # is refused rather than guessed at.
    def url_user(url)
      uri = URI.parse(url)
      query = uri.query ? URI.decode_www_form(uri.query) : []
      named = [uri.user && URI.decode_uri_component(uri.user)]
      named += query.filter_map { |key, value| value if URL_USER_PARAMETERS.include?(key) }
      users = named.reject { |user| blank?(user) }.uniq
      raise ConfigurationError, "A database URL names more than one user: name it once" if users.size > 1

      users.first
    rescue URI::InvalidURIError, ArgumentError
      raise ConfigurationError, "A database URL could not be parsed"
    end

    def blank?(value)
      value.nil? || value.strip.empty?
    end
  end
end
