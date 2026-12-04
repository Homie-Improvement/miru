# frozen_string_literal: true

module TimekeepingDemo
  # Starts the demo's containers, each through its own `docker run` client
  # spawned with exactly the environment its ProcessSpec holds, and stops all
  # of them together. Every decision about what runs, from which image and
  # with which keys is made in RuntimePlan; this class only carries it out.
  class Supervisor
    class ProcessFailed < StandardError; end

    STOP_GRACE_SECONDS = 10
    POLL_SECONDS = 0.25

    # Answers a callable that runs one docker subcommand, such as
    # `rm -f <name>`, with exactly env, and answers whether it succeeded. A
    # launcher passes the Docker client settings its containers' clients get,
    # so removing and stopping by name reach the daemon the containers run on.
    # Its output is dropped: it can name a container but never needs to reach
    # the launcher's terminal.
    def self.docker_client(env)
      lambda do |*args|
        system(env, "docker", *args, unsetenv_others: true, out: File::NULL, err: File::NULL)
      end
    end

    # containers_path: a file that receives every container name, one per
    # line, before that container's `docker run` starts. A launcher killed
    # before it can stop them leaves its containers running; the file lets
    # whoever started the launcher find and stop them. nil records nothing.
    # docker: called with the arguments of one docker subcommand.
    def initialize(output: $stderr, containers_path: nil, docker: Supervisor.docker_client(ENV.to_h))
      @output = output
      @containers_path = containers_path
      @docker = docker
    end

    # Runs each prepare spec (one per application, such as db:prepare in a
    # container) to the end, one after another. Raises ProcessFailed when one
    # fails, or when one of stop_signals arrives first. The signals are
    # trapped as in run, so a stop request is read between steps rather than
    # raised as an exception in the middle of starting a container.
    def prepare(specs, stop_signals: [])
      stop_pipe, previous_handlers = trap_stop_signals(stop_signals)
      specs.each do |spec|
        pid = start(spec)
        running = { pid => spec.name }
        exited = nil
        begin
          exited = wait_for_stop_or_exit(running, stop_pipe.first)
        ensure
          # Reached without an exit when a stop was requested or the wait was
          # interrupted: stop the prepare container with the launcher.
          stop([pid], running, [spec.container]) unless exited
        end
        raise ProcessFailed, "stopped before #{spec.name} finished" unless exited
        raise ProcessFailed, "#{spec.name} failed (#{exited.fetch(:status)})" unless exited.fetch(:status).success?
      end
    ensure
      previous_handlers&.each { |signal, handler| Signal.trap(signal, handler) }
      stop_pipe&.each(&:close)
    end

    # Starts every container and blocks until one of stop_signals arrives,
    # then stops them all. If any container exits on its own, the rest are
    # stopped and ProcessFailed is raised, so the runtime never keeps going
    # with a worker or web app missing.
    def run(specs, stop_signals:)
      stop_pipe, previous_handlers = trap_stop_signals(stop_signals)
      running = {}
      # Each docker client leads its own process group, whose id is its pid.
      # The groups are kept apart from the unreaped clients because a client
      # can exit while processes it forked keep running.
      groups = []
      containers = []
      specs.each do |spec|
        containers << spec.container
        pid = start(spec)
        running[pid] = spec.name
        groups << pid
        @output.puts "timekeeping-demo: started #{spec.name}"
      end
      exited = wait_for_stop_or_exit(running, stop_pipe.first)
      raise ProcessFailed, "#{exited.fetch(:name)} exited (#{exited.fetch(:status)}); stopped the rest" if exited
    ensure
      stop(groups, running, containers) if groups
      previous_handlers&.each { |signal, handler| Signal.trap(signal, handler) }
      stop_pipe&.each(&:close)
    end

    private

      # Records the name first, so a launcher killed between these steps
      # still leaves the container findable, then removes a container of the
      # same name that a killed launcher left behind. Only this spec's own
      # name is removed, so the other application's containers are never
      # touched.
      def start(spec)
        record_container(spec.container)
        @docker.call("rm", "-f", spec.container)
        spawn(spec)
      end

      # The trap handler only writes to a pipe, because a trap handler may not
      # take locks; the main loop reads it. Answers the pipe and the handlers
      # the traps replaced. bin/timekeeping-demo loads this file without
      # Rails, so ActiveSupport's index_with is not available.
      def trap_stop_signals(stop_signals)
        pipe = IO.pipe
        previous = stop_signals.to_h do |signal| # rubocop:disable Rails/IndexWith
          [signal, Signal.trap(signal) { pipe.last.write_nonblock(".", exception: false) }]
        end
        [pipe, previous]
      end

      def wait_for_stop_or_exit(running, stop_requested)
        loop do
          running.each_key do |pid|
            reaped, status = Process.wait2(pid, Process::WNOHANG)
            next unless reaped

            name = running.delete(pid)
            return { name:, status: }
          end
          return nil if stop_requested.wait_readable(POLL_SECONDS)
        end
      end

      # Sends TERM to every docker client's group, which the client passes on
      # to its container, then asks Docker to stop the containers by name
      # within STOP_GRACE_SECONDS. A container keeps running when only its
      # client is killed, so stopping by name is what ends it. Then waits for
      # the clients, removes the containers and KILLs any group still holding
      # a process.
      def stop(groups, running, containers)
        groups.each { |group| signal_group("TERM", group) }
        @docker.call("stop", "-t", STOP_GRACE_SECONDS.to_s, *containers) unless containers.empty?
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + STOP_GRACE_SECONDS
        loop do
          # Reaping keeps an exited leader from staying in its group as a zombie.
          running.delete_if { |pid, _name| reaped?(pid) }
          break if groups.none? { |group| group_alive?(group) }
          break if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

          sleep POLL_SECONDS
        end
        @docker.call("rm", "-f", *containers) unless containers.empty?
        groups.each { |group| signal_group("KILL", group) }
        running.each_key { |pid| reap(pid) }
        running.clear
      end

      # Appends and flushes at once, so the name is on disk even if the
      # launcher is killed before its next step.
      def record_container(name)
        return unless @containers_path

        File.open(@containers_path, "a") do |file|
          file.puts(name)
          file.flush
        end
      end

      def signal_group(signal, group)
        Process.kill(signal, -group)
      rescue Errno::ESRCH
        nil
      end

      def group_alive?(group)
        Process.kill(0, -group)
        true
      rescue Errno::ESRCH
        false
      end

      def reaped?(pid)
        !Process.wait(pid, Process::WNOHANG).nil?
      rescue Errno::ECHILD
        true
      end

      def reap(pid)
        Process.wait(pid)
      rescue Errno::ECHILD
        nil
      end

      # unsetenv_others drops everything the caller holds, so the docker
      # client gets only spec.env. The unbundled block keeps the launcher's
      # own Bundler setup from leaking in when it runs under one.
      def spawn(spec)
        with_unbundled_env do
          Process.spawn(spec.env, *spec.argv, unsetenv_others: true, pgroup: true)
        end
      end

      def with_unbundled_env(&)
        defined?(Bundler) ? Bundler.with_unbundled_env(&) : yield
      end
  end
end
