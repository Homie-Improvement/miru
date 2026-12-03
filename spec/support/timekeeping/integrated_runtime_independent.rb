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
# launchers and every process group they recorded.
class IndependentRuntime < IntegratedRuntime
  class RestartError < StandardError; end

  APPLICATIONS = %i[monolith timekeeping].freeze
  STATE_DIR = TimekeepingDemo::CLI::DEFAULT_STATE_DIR
  KILL_WAIT_SECONDS = 15

  # What one restart showed. groups are an application's deployed processes:
  # its launcher and every process group the launcher started (a queue
  # supervisor may replace a worker inside its own group, which redeploys
  # nothing). versions are the parsed versions-<app>.json files.
  Restart = Data.define(:app, :fixed_app, :fixed_groups_before, :fixed_groups_after, :restarted_groups_before,
                        :restarted_groups_after, :versions_before, :versions_after, :restarted_version_rewritten)

  def self.launch(root:, env:, credentials:, ports:, app: nil)
    spawn_env, argv, options = super(root:, env:, credentials:, ports:)
    [spawn_env, [*argv, *app&.to_s], options]
  end

  def self.versions_path(root, app)
    File.join(root, STATE_DIR, TimekeepingDemo::CLI.versions_file(app))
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
  # it again from the current source and waits until both answer.
  #
  # Every process of app gets KILL, never TERM, so nothing it was doing can
  # finish on the way down. For Timekeeping its database goes down with it:
  # new connections are refused and every open session is ended before the
  # processes are killed, and connections are allowed again only just before
  # the restart. The other application's processes and its recorded version
  # are read before and after.
  def restart!(app)
    fixed_app = (APPLICATIONS - [app]).first
    fixed_groups_before = application_groups(fixed_app)
    restarted_groups_before = application_groups(app)
    versions_before = read_versions
    restarted_at = Time.now
    with_database_down(app) { kill_application!(app) }
    FileUtils.rm_f(File.join(@root, TIMEKEEPING_PID_FILE)) if app == :timekeeping
    start_launcher(app)
    wait_until_ready
    Restart.new(app:, fixed_app:, fixed_groups_before:, fixed_groups_after: application_groups(fixed_app),
                restarted_groups_before:, restarted_groups_after: application_groups(app),
                versions_before:, versions_after: read_versions,
                restarted_version_rewritten: File.mtime(self.class.versions_path(@root, app)) >= restarted_at)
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

    # The launcher's group and the group of every process it started: the
    # supervisor makes each of its children a group leader, and their own
    # workers stay in that group.
    def application_groups(app)
      launcher = launchers.fetch(app)
      [launcher, *process_table.filter_map { |row| row.fetch(:pid) if row.fetch(:ppid) == launcher }].sort
    end

    def process_table
      output, status = Open3.capture2("ps", "-A", "-o", "pid=,ppid=")
      raise RestartError, "ps could not list processes" unless status.success?

      output.each_line.map do |line|
        pid, ppid = line.split.map { |value| Integer(value, 10) }
        { pid:, ppid: }
      end
    end

    def kill_application!(app)
      groups = application_groups(app)
      groups.each { |group| self.class.kill_group(group) }
      deadline = monotonic_now + KILL_WAIT_SECONDS
      until groups.none? { |group| self.class.group_alive?(group) }
        reap_one(app, Process::WNOHANG)
        groups.each { |group| reap_exited_members(group) }
        raise RestartError, "#{app} processes were still alive after KILL" if monotonic_now > deadline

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

    def read_versions
      APPLICATIONS.to_h do |app|
        path = self.class.versions_path(@root, app)
        [app, File.exist?(path) ? JSON.parse(File.read(path)) : nil]
      end
    end
end
