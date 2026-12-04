# frozen_string_literal: true

require "json"
require "open3"
require "tempfile"

# The demo runtime as two independently deployed applications: one
# `bin/timekeeping-demo up <app>` launcher per application, given the same
# credentials and ports, so either can be stopped and started again while the
# other keeps running (AC4, docs/architecture/timekeeping-soa.md sections 11.1
# and 13). Selected by tagging an :integrated_runtime example with
# :independent_launchers; teardown is IntegratedRuntime's own, over both
# launchers and every container they recorded.
class IndependentRuntime < IntegratedRuntime
  class RestartError < StandardError; end

  APPLICATIONS = %i[monolith timekeeping].freeze
  STATE_DIR = TimekeepingDemo::CLI::DEFAULT_STATE_DIR
  KILL_WAIT_SECONDS = 15
  # Answers a container's full ID, whether it is running and the ID of the
  # image it runs.
  CONTAINER_STATE_FORMAT = "{{.Id}} {{.State.Running}} {{.Image}}"

  def self.launch(root:, env:, credentials:, ports:, app: nil)
    spawn_env, argv, options = super(root:, env:, credentials:, ports:)
    [spawn_env, [*argv, *app&.to_s], options]
  end

  def self.versions_path(root, app)
    File.join(root, STATE_DIR, TimekeepingDemo::CLI.versions_file(app))
  end

  # app's own record in versions-<app>.json, or nil when the file is missing
  # or holds no record for app. Raises when the file records any other
  # application, because each launcher must record only the application it
  # deployed; a file naming both would let one deploy claim the other's.
  def self.read_version(root, app)
    path = versions_path(root, app)
    return nil unless File.exist?(path)

    record = JSON.parse(File.read(path))
    raise RestartError, "#{path} is not a JSON object" unless record.is_a?(Hash)

    others = record.keys - [app.to_s]
    raise RestartError, "#{path} records #{others.join(', ')} besides #{app}" if others.any?

    record[app.to_s]
  end

  # The containers of app that run until stopped: one per Procfile.timekeeping
  # line. Its db:prepare container is left out, because it removes itself
  # once it has finished.
  def self.process_containers(root, app)
    procfile = File.read(File.join(root, TimekeepingDemo::CLI::PROCFILE))
    TimekeepingDemo::RuntimePlan.procfile_entries(procfile).filter_map do |name, _command|
      "#{TimekeepingDemo::RuntimePlan::CONTAINER_PREFIX}#{name}" if TimekeepingDemo::RuntimePlan.application_of(name) == app
    end
  end

  # The ID and image of each of app's process containers, in Procfile order,
  # as RestartVerdict::Container values. Raises when one was never recorded
  # or is not running, so a missing process fails the restart proof instead
  # of shrinking what it compares.
  def self.process_container_ids(root, app, env:)
    names = process_containers(root, app)
    unrecorded = names - recorded_containers(root)
    raise RestartError, "#{app} containers were never recorded: #{unrecorded.join(', ')}" if unrecorded.any?

    names.map do |name|
      id, running, image = docker(env, "inspect", "--format", CONTAINER_STATE_FORMAT, name).to_s.split
      raise RestartError, "#{app} container #{name} is not running" unless id && running == "true"

      RestartVerdict::Container.new(id:, image:)
    end
  end

  def process_groups
    (launchers.values + self.class.recorded_groups(@root)).uniq
  end

  # Starts the Timekeeping launcher first, then the monolith's, and stops
  # both on every way out short of readiness.
  def boot!
    ready = false
    APPLICATIONS.reverse_each { |app| start_launcher(app) }
    wait_until_ready
    ready = true
  ensure
    stop! unless ready
  end

  def stop!
    super
  ensure
    launcher_logs.each_value(&:close!)
    launcher_logs.clear
  end

  # Stops app abruptly while the other application keeps running, then starts
  # it again under a new launcher, which rebuilds its image and runs new
  # containers from the resolved image ID, and waits until both answer.
  #
  # app's launcher and every one of its containers get KILL, never TERM, so
  # nothing it was doing can finish on the way down. For Timekeeping its database goes down with it:
  # new connections are refused and every open session is ended before the
  # processes are killed, and connections are allowed again only just before
  # the restart. Both applications are snapshotted before and after, as
  # RestartVerdict::Deployment values, for RestartVerdict.failures to judge.
  #
  # The versions file counts as rewritten when its mtime is at or after the
  # moment the restart began; RestartVerdict also checks that the recorded
  # image is the one the new containers run.
  def restart!(app)
    fixed_app = (APPLICATIONS - [app]).first
    fixed_before = deployment(fixed_app)
    restarted_before = deployment(app)
    restarted_at = Time.now
    with_database_down(app) { kill_application!(app) }
    start_launcher(app)
    wait_until_ready
    RestartVerdict::Restart.new(
      app:, fixed_app:, fixed_before:, fixed_after: deployment(fixed_app), restarted_before:,
      restarted_after: deployment(app),
      restarted_version_rewritten: File.mtime(self.class.versions_path(@root, app)) >= restarted_at
    )
  end

  private

    def launchers
      @launchers ||= {}
    end

    def launcher_reaped
      @launcher_reaped_by_app ||= {}
    end

    def launcher_logs
      @launcher_logs ||= {}
    end

    def start_launcher(app)
      launcher_logs[app]&.close!
      launcher_logs[app] = Tempfile.new(["timekeeping-demo-#{app}", ".log"])
      spawn_env, argv, options = self.class.launch(root: @root, env: @env, credentials:, ports: @ports, app:)
      launchers[app] = Process.spawn(spawn_env, *argv, **options, out: launcher_logs[app].path, err: [:child, :out])
      self.class.record_group(@root, launchers[app])
      launcher_reaped[app] = false
    end

    def signal_launcher(signal)
      launchers.each_value do |pid|
        Process.kill(signal, -pid)
      rescue Errno::ESRCH, Errno::EPERM
        nil
      end
    end

    # True once any launcher has exited, so a launcher that dies during boot
    # fails the boot. flags 0 waits for every launcher.
    def reap_launcher(flags)
      launchers.keys.map { |app| reap_one(app, flags) }.any?
    end

    def reap_one(app, flags)
      return true if launcher_reaped[app]

      launcher_reaped[app] = !Process.wait(launchers.fetch(app), flags).nil?
    rescue Errno::ECHILD
      launcher_reaped[app] = true
    end

    def deployment(app)
      RestartVerdict::Deployment.new(launcher: launchers.fetch(app).to_s,
                                     containers: self.class.process_container_ids(@root, app, env: @env),
                                     version: self.class.read_version(@root, app))
    end

    # The launcher's group and the group of every docker client it started:
    # the supervisor makes each of its children a group leader.
    def launcher_groups(app)
      launcher = launchers.fetch(app)
      [launcher, *process_table.filter_map { |row| row.fetch(:pid) if row.fetch(:ppid) == launcher }]
    end

    def process_table
      output, status = Open3.capture2("ps", "-A", "-o", "pid=,ppid=")
      raise RestartError, "ps could not list processes" unless status.success?

      output.each_line.map do |line|
        pid, ppid = line.split.map { |value| Integer(value, 10) }
        { pid:, ppid: }
      end
    end

    # A killed docker client leaves its container running, so the containers
    # are killed by name too. The wait lasts until Docker no longer lists
    # them at all, because a container still being removed keeps its name and
    # the next launch could not reuse it.
    def kill_application!(app)
      groups = launcher_groups(app)
      containers = self.class.process_containers(@root, app)
      groups.each { |group| self.class.kill_group(group) }
      self.class.kill_containers(containers, env: @env)
      deadline = monotonic_now + KILL_WAIT_SECONDS
      until groups.none? { |group| self.class.group_alive?(group) } &&
            self.class.listed_containers(containers, env: @env, all: true).empty?
        reap_one(app, Process::WNOHANG)
        groups.each { |group| reap_exited_members(group) }
        raise RestartError, "#{app} processes or containers were still alive after KILL" if monotonic_now > deadline

        sleep POLL_SECONDS
      end
      reap_one(app, 0)
    end

    # Timekeeping's database is cut while its processes are killed: no new
    # connection is admitted and every open one is ended. The monolith's
    # database is the test process's own and stays up.
    def with_database_down(app)
      return yield unless app == :timekeeping

      name = TimekeepingDatabaseReset.database_name(@env.fetch(TIMEKEEPING_DATABASE_URL))
      quoted = ActiveRecord::Base.connection.quote_table_name(name)
      ActiveRecord::Base.connection.execute("ALTER DATABASE #{quoted} WITH ALLOW_CONNECTIONS false")
      begin
        ActiveRecord::Base.connection.select_all(
          "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname = $1 AND pid <> pg_backend_pid()",
          "timekeeping database down", [name]
        )
        yield
      ensure
        ActiveRecord::Base.connection.execute("ALTER DATABASE #{quoted} WITH ALLOW_CONNECTIONS true")
      end
    end
end
