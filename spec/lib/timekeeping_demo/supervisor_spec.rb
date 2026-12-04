# frozen_string_literal: true

require "rails_helper"
require "stringio"
require "tmpdir"

RSpec.describe TimekeepingDemo::Supervisor do
  # True once the process is gone, or is only a zombie left for init to reap.
  def demo_supervisor_process_ended?(pid)
    Process.kill(0, pid)
    File.read("/proc/#{pid}/stat").split[2] == "Z"
  rescue Errno::ESRCH, Errno::ENOENT
    true
  end

  # A spec whose argv stands in for `docker run`, with the container name the
  # plan gives it.
  def demo_supervisor_container_spec(name, argv)
    TimekeepingDemo::ProcessSpec.new(name:, app: name.split("_").first.to_sym, container: "timekeeping-demo-#{name}",
                                     argv:, env: { "PATH" => ENV.fetch("PATH") })
  end

  # Records every docker subcommand instead of running Docker.
  def demo_supervisor_recording_docker(calls)
    lambda do |*args, **|
      calls << args.flatten.map(&:to_s)
      true
    end
  end

  # Ruby source for a docker runner that runs nothing, for the launcher
  # processes these specs spawn.
  def demo_supervisor_no_docker
    "->(*) { true }"
  end

  it "stops a process its leader forked even after that leader has exited" do
    Dir.mktmpdir("timekeeping-demo-supervisor") do |dir|
      child_pid_file = File.join(dir, "child.pid")
      # The leader starts a child that ignores TERM, records its pid, then exits.
      script = <<~SH
        sh -c 'trap "" TERM; while :; do sleep 1; done' &
        echo $! > #{child_pid_file}
        exit 3
      SH
      spec = demo_supervisor_container_spec("monolith_leader", ["sh", "-c", script])

      expect do
        described_class.new(output: StringIO.new, docker: demo_supervisor_recording_docker([]))
                       .run([spec], stop_signals: [])
      end.to raise_error(TimekeepingDemo::Supervisor::ProcessFailed, /monolith_leader exited/)

      child_pid = Integer(File.read(child_pid_file).strip, 10)
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5
      sleep 0.1 until demo_supervisor_process_ended?(child_pid) || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
      expect(demo_supervisor_process_ended?(child_pid)).to be(true)
    end
  end

  # Runs Ruby code in a separate launcher process that loads only the demo
  # library, as bin/timekeeping-demo does, so the spec can signal it.
  def spawn_demo_supervisor_launcher(code, *args)
    lib = Rails.root.join("lib").to_s
    Process.spawn(RbConfig.ruby, "-I", lib, "-rstringio", "-rtimekeeping_demo/process_spec",
                  "-rtimekeeping_demo/supervisor", "-e", code, *args)
  end

  # Cleans up after a failed example, so no process outlives the spec.
  def kill_demo_supervisor_leftover(pid)
    Process.kill("KILL", pid) if pid
  rescue Errno::ESRCH
    nil
  end

  def wait_for_demo_supervisor_file(path)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 10
    until File.exist?(path) && !File.read(path).strip.empty?
      raise "#{path} was not written" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

      sleep 0.05
    end
    Integer(File.read(path).strip, 10)
  end

  it "stops every process group, including a child that ignores TERM, when the launcher receives TERM" do
    Dir.mktmpdir("timekeeping-demo-supervisor") do |dir|
      child_pid_file = File.join(dir, "child.pid")
      # The leader keeps running beside a child that ignores TERM.
      script = <<~SH
        sh -c 'trap "" TERM; while :; do sleep 1; done' &
        echo $! > #{child_pid_file}
        wait
      SH
      code = <<~RUBY
        spec = TimekeepingDemo::ProcessSpec.new(name: "monolith_leader", app: :monolith,
                                                container: "timekeeping-demo-monolith_leader",
                                                argv: ["sh", "-c", ARGV[0]], env: { "PATH" => ENV.fetch("PATH") })
        TimekeepingDemo::Supervisor.new(output: StringIO.new, docker: #{demo_supervisor_no_docker})
                                   .run([spec], stop_signals: %w[TERM])
      RUBY
      launcher = spawn_demo_supervisor_launcher(code, script)
      begin
        child_pid = wait_for_demo_supervisor_file(child_pid_file)
        Process.kill("TERM", launcher)
        _, status = Process.wait2(launcher)

        expect(status).to be_success
        expect(demo_supervisor_process_ended?(child_pid)).to be(true)
      ensure
        kill_demo_supervisor_leftover(launcher)
        kill_demo_supervisor_leftover(child_pid)
      end
    end
  end

  it "stops a running prepare container when the launcher receives TERM during preparation" do
    Dir.mktmpdir("timekeeping-demo-supervisor") do |dir|
      prepare_pid_file = File.join(dir, "prepare.pid")
      calls_file = File.join(dir, "docker_calls")
      # Stands in for `docker run ... bin/rails db:prepare`: records its pid and keeps running.
      prepare_script = "echo $$ > #{prepare_pid_file}; while :; do sleep 1; done"
      code = <<~RUBY
        spec = TimekeepingDemo::ProcessSpec.new(name: "monolith_prepare", app: :monolith,
                                                container: "timekeeping-demo-monolith_prepare",
                                                argv: ["sh", "-c", ARGV[0]], env: { "PATH" => ENV.fetch("PATH") })
        docker = ->(*args) { File.open(ARGV[1], "a") { |file| file.puts(args.join(" ")) } }
        TimekeepingDemo::Supervisor.new(output: StringIO.new, docker:).prepare([spec])
      RUBY
      launcher = spawn_demo_supervisor_launcher(code, prepare_script, calls_file)
      begin
        prepare_pid = wait_for_demo_supervisor_file(prepare_pid_file)
        Process.kill("TERM", launcher)
        Process.wait(launcher)

        expect(demo_supervisor_process_ended?(prepare_pid)).to be(true)
        expect(File.read(calls_file).lines.map(&:chomp))
          .to include("stop -t #{described_class::STOP_GRACE_SECONDS} timekeeping-demo-monolith_prepare")
      ensure
        kill_demo_supervisor_leftover(launcher)
        kill_demo_supervisor_leftover(prepare_pid)
      end
    end
  end

  it "prepare with trapped stop signals stops the running container on TERM, raises ProcessFailed and starts no later prepare" do
    Dir.mktmpdir("timekeeping-demo-supervisor") do |dir|
      prepare_pid_file = File.join(dir, "prepare.pid")
      calls_file = File.join(dir, "docker_calls")
      outcome_file = File.join(dir, "outcome")
      later_prepare_file = File.join(dir, "later_prepare_started")
      code = <<~RUBY
        script, calls, outcome, later = ARGV
        specs = [
          TimekeepingDemo::ProcessSpec.new(name: "monolith_prepare", app: :monolith,
                                           container: "timekeeping-demo-monolith_prepare",
                                           argv: ["sh", "-c", script], env: { "PATH" => ENV.fetch("PATH") }),
          TimekeepingDemo::ProcessSpec.new(name: "timekeeping_prepare", app: :timekeeping,
                                           container: "timekeeping-demo-timekeeping_prepare",
                                           argv: ["sh", "-c", "touch \#{later}"], env: { "PATH" => ENV.fetch("PATH") })
        ]
        docker = ->(*args) { File.open(calls, "a") { |file| file.puts(args.join(" ")) } }
        begin
          TimekeepingDemo::Supervisor.new(output: StringIO.new, docker:).prepare(specs, stop_signals: %w[TERM])
          File.write(outcome, "finished")
        rescue TimekeepingDemo::Supervisor::ProcessFailed => e
          File.write(outcome, e.message)
        end
      RUBY
      prepare_script = "echo $$ > #{prepare_pid_file}; while :; do sleep 1; done"
      launcher = spawn_demo_supervisor_launcher(code, prepare_script, calls_file, outcome_file, later_prepare_file)
      begin
        prepare_pid = wait_for_demo_supervisor_file(prepare_pid_file)
        Process.kill("TERM", launcher)
        _, status = Process.wait2(launcher)

        expect(status).to be_success
        expect(File.read(outcome_file)).to eq("stopped before monolith_prepare finished")
        expect(demo_supervisor_process_ended?(prepare_pid)).to be(true)
        expect(File.read(calls_file).lines.map(&:chomp)).to eq(
          [
            "rm -f timekeeping-demo-monolith_prepare",
            "stop -t #{described_class::STOP_GRACE_SECONDS} timekeeping-demo-monolith_prepare",
            "rm -f timekeeping-demo-monolith_prepare"
          ]
        )
        expect(File.exist?(later_prepare_file)).to be(false)
      ensure
        kill_demo_supervisor_leftover(launcher)
        kill_demo_supervisor_leftover(prepare_pid)
      end
    end
  end

  it "docker_client runs docker with exactly the env it was given and answers whether it succeeded" do
    Dir.mktmpdir("supervisor-docker-env") do |dir|
      log = File.join(dir, "calls")
      File.write(File.join(dir, "docker"), <<~SH)
        #!/bin/sh
        echo "$* ${DOCKER_HOST:-unset} ${SUPERVISOR_AMBIENT:-unset}" >> #{log}
        [ "$1" != fail ]
      SH
      File.chmod(0o755, File.join(dir, "docker"))
      docker = described_class.docker_client({ "PATH" => "#{dir}:/usr/bin:/bin", "DOCKER_HOST" => "unix:///selected.sock" })

      ambient = { "DOCKER_HOST" => "unix:///ambient.sock", "SUPERVISOR_AMBIENT" => "leaked" }
      saved = ENV.to_h.slice(*ambient.keys)
      begin
        ENV.update(ambient)
        answers = [docker.call("rm", "-f", "timekeeping-demo-monolith_web"), docker.call("fail")]
      ensure
        ambient.each_key { |key| saved.key?(key) ? ENV[key] = saved[key] : ENV.delete(key) }
      end

      expect(answers).to eq([true, false])
      expect(File.readlines(log, chomp: true))
        .to eq(["rm -f timekeeping-demo-monolith_web unix:///selected.sock unset", "fail unix:///selected.sock unset"])
    end
  end

  it "run appends and flushes each container name to containers_path before the next spawn" do
    Dir.mktmpdir("timekeeping-demo-containers") do |dir|
      containers_path = File.join(dir, "containers")
      sleeper = ["sh", "-c", "while :; do sleep 1; done"]
      specs = [
        demo_supervisor_container_spec("monolith_web", sleeper),
        demo_supervisor_container_spec("monolith_worker", sleeper),
        # Exits at once, so run raises ProcessFailed and stops the other two.
        demo_supervisor_container_spec("timekeeping_web", ["sh", "-c", "exit 0"])
      ]
      seen_at_spawn = []
      allow(Process).to receive(:spawn).and_wrap_original do |original, *args, **kwargs|
        seen_at_spawn << File.read(containers_path)
        original.call(*args, **kwargs)
      end

      expect do
        described_class.new(output: StringIO.new, containers_path:, docker: demo_supervisor_recording_docker([]))
                       .run(specs, stop_signals: [])
      end.to raise_error(TimekeepingDemo::Supervisor::ProcessFailed)

      names = specs.map(&:container)
      expect(seen_at_spawn).to eq([names.take(1), names.take(2), names].map { |taken| taken.map { |name| "#{name}\n" }.join })
      expect(File.read(containers_path)).to eq(names.map { |name| "#{name}\n" }.join)
    end
  end

  it "stops the containers it started by name with docker stop, then removes them with docker rm -f" do
    Dir.mktmpdir("timekeeping-demo-containers") do |dir|
      calls = []
      specs = [
        demo_supervisor_container_spec("timekeeping_web", ["sh", "-c", "while :; do sleep 1; done"]),
        demo_supervisor_container_spec("timekeeping_relay", ["sh", "-c", "exit 3"])
      ]

      expect do
        described_class.new(output: StringIO.new, containers_path: File.join(dir, "containers"),
                            docker: demo_supervisor_recording_docker(calls)).run(specs, stop_signals: [])
      end.to raise_error(TimekeepingDemo::Supervisor::ProcessFailed, /timekeeping_relay exited/)

      names = specs.map(&:container)
      expect(calls).to eq([
                            ["rm", "-f", names[0]],
                            ["rm", "-f", names[1]],
                            ["stop", "-t", described_class::STOP_GRACE_SECONDS.to_s, *names],
                            ["rm", "-f", *names]
                          ])
    end
  end

  it "prepare runs each spec's argv in turn and raises ProcessFailed when one fails" do
    Dir.mktmpdir("timekeeping-demo-containers") do |dir|
      ran_path = File.join(dir, "ran")
      specs = [
        demo_supervisor_container_spec("monolith_prepare", ["sh", "-c", "echo monolith >> #{ran_path}"]),
        demo_supervisor_container_spec("timekeeping_prepare", ["sh", "-c", "echo timekeeping >> #{ran_path}; exit 4"])
      ]

      expect do
        described_class.new(output: StringIO.new, docker: demo_supervisor_recording_docker([])).prepare(specs)
      end.to raise_error(TimekeepingDemo::Supervisor::ProcessFailed, /timekeeping_prepare failed/)
      expect(File.read(ran_path).lines.map(&:chomp)).to eq(%w[monolith timekeeping])
    end
  end

  it "leaves every started container name in the file after the launcher is KILLed" do
    Dir.mktmpdir("timekeeping-demo-containers") do |dir|
      containers_path = File.join(dir, "containers")
      client_pids_path = File.join(dir, "client_pids")
      code = <<~RUBY
        argv = ["sh", "-c", "echo $$ >> \#{ARGV[1]}; exec sleep 60"]
        specs = %w[monolith_web timekeeping_web].map do |name|
          TimekeepingDemo::ProcessSpec.new(name:, app: name.split("_").first.to_sym, container: "timekeeping-demo-\#{name}",
                                           argv:, env: { "PATH" => ENV.fetch("PATH") })
        end
        TimekeepingDemo::Supervisor.new(output: StringIO.new, containers_path: ARGV[0], docker: #{demo_supervisor_no_docker})
                                   .run(specs, stop_signals: %w[TERM])
      RUBY
      launcher = spawn_demo_supervisor_launcher(code, containers_path, client_pids_path)
      begin
        recorded = []
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 10
        until recorded.size == 2 || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
          sleep 0.05
          recorded = File.exist?(containers_path) ? File.read(containers_path).lines.map(&:chomp) : []
        end
        Process.kill("KILL", launcher)
        Process.wait(launcher)

        expect(File.read(containers_path).lines.map(&:chomp))
          .to eq(%w[timekeeping-demo-monolith_web timekeeping-demo-timekeeping_web])
      ensure
        kill_demo_supervisor_leftover(launcher)
        # The stand-in clients outlive the KILLed launcher; end them here.
        client_pids = File.exist?(client_pids_path) ? File.read(client_pids_path).split : []
        client_pids.each { |pid| kill_demo_supervisor_leftover(Integer(pid, 10)) }
      end
    end
  end

  it "writes no file when containers_path is nil" do
    Dir.mktmpdir("timekeeping-demo-containers") do |dir|
      spec = demo_supervisor_container_spec("monolith_web", ["sh", "-c", "exit 0"])

      expect do
        described_class.new(output: StringIO.new, docker: demo_supervisor_recording_docker([]))
                       .run([spec], stop_signals: [])
      end.to raise_error(TimekeepingDemo::Supervisor::ProcessFailed)
      expect(Dir.children(dir)).to be_empty
    end
  end

  it "records only container names in the containers file, never a value from the spec environment" do
    Dir.mktmpdir("timekeeping-demo-containers") do |dir|
      containers_path = File.join(dir, "containers")
      secret_env = {
        "PATH" => ENV.fetch("PATH"),
        "TIMEKEEPING_TOKEN_PRIVATE_KEY" => "-----BEGIN PRIVATE KEY-----containers-file-secret",
        "TIMEKEEPING_SERVICE_TOKEN" => "containers-file-service-token",
        "DB_PASS" => "containers-file-db-password"
      }
      prepare_spec = TimekeepingDemo::ProcessSpec.new(name: "monolith_prepare", app: :monolith,
                                                      container: "timekeeping-demo-monolith_prepare",
                                                      argv: ["sh", "-c", "exit 0"], env: secret_env)
      web_spec = TimekeepingDemo::ProcessSpec.new(name: "monolith_web", app: :monolith,
                                                  container: "timekeeping-demo-monolith_web",
                                                  argv: ["sh", "-c", "exit 3"], env: secret_env)
      supervisor = described_class.new(output: StringIO.new, containers_path:, docker: double("docker").as_null_object)

      supervisor.prepare([prepare_spec])
      expect { supervisor.run([web_spec], stop_signals: []) }
        .to raise_error(TimekeepingDemo::Supervisor::ProcessFailed)

      # "No secret value appears on a docker run command line, in versions files or in the containers file, and no port is exposed beyond 127.0.0.1."
      text = File.read(containers_path)
      expect(text.lines.map(&:chomp)).to include("timekeeping-demo-monolith_web")
      leaked = secret_env.except("PATH").values.any? { |secret| text.include?(secret) }
      expect(leaked).to be(false)
      expect(text).not_to include("PRIVATE KEY")
    end
  end

  it "prepare runs the spec's own container argv after recording its container name and removing only that same-named leftover" do
    Dir.mktmpdir("timekeeping-demo-containers") do |dir|
      containers_path = File.join(dir, "containers")
      seen_path = File.join(dir, "seen")
      docker_calls = []
      docker = lambda do |*args, **|
        docker_calls << args.flatten.map(&:to_s)
        true
      end
      name = "timekeeping-demo-timekeeping_prepare"
      # Stands in for `docker run ... bin/rails db:prepare`: it copies what the
      # containers file held at the moment it was started.
      argv = ["sh", "-c", "cat #{containers_path} > #{seen_path}"]
      spec = TimekeepingDemo::ProcessSpec.new(name: "timekeeping_prepare", app: :timekeeping, container: name,
                                              argv:, env: { "PATH" => ENV.fetch("PATH") })

      described_class.new(output: StringIO.new, containers_path:, docker:).prepare([spec])

      # "It runs the prepare command from the spec instead of `PREPARE_COMMAND`, and it starts and stops containers by name, recorded in a containers file that replaces the process groups file."
      expect(File.read(seen_path).lines.map(&:chomp)).to include(name)
      # "A launcher killed abruptly leaves its containers running, so the next launch must not meet a leftover container with the same name."
      removal = docker_calls.find { |call| call.include?("rm") && call.include?(name) }
      expect(removal).not_to be_nil
      expect(docker_calls.flatten.any? { |argument| argument.start_with?("timekeeping-demo-monolith") }).to be(false)
    end
  end

  it "removes a leftover container of the same name before starting it, and only for this launch's own names" do
    Dir.mktmpdir("timekeeping-demo-leftover") do |dir|
      started_marker = File.join(dir, "started")
      containers_path = File.join(dir, "containers")
      docker_calls = []
      docker = lambda do |*args, **|
        docker_calls << { args: args.flatten.map(&:to_s), started: File.exist?(started_marker) }
        true
      end
      spec = TimekeepingDemo::ProcessSpec.new(name: "monolith_web", app: :monolith,
                                              container: "timekeeping-demo-monolith_web",
                                              argv: ["sh", "-c", "touch #{started_marker}; exit 3"],
                                              env: { "PATH" => ENV.fetch("PATH") })

      begin
        described_class.new(output: StringIO.new, containers_path:, docker:).run([spec], stop_signals: [])
      rescue TimekeepingDemo::Supervisor::ProcessFailed
        nil
      end

      # "A launcher killed abruptly leaves its containers running, so the next launch must not meet a leftover container with the same name."
      removal = docker_calls.find do |call|
        call[:args].include?("rm") && call[:args].include?("-f") && call[:args].include?("timekeeping-demo-monolith_web")
      end
      expect(removal).not_to be_nil
      expect(removal[:started]).to be(false)
      expect(docker_calls.flat_map { |call| call[:args] }.grep(/\Atimekeeping-demo-timekeeping_/)).to eq([])
      expect(File.read(containers_path).lines.map(&:chomp)).to include("timekeeping-demo-monolith_web")
    end
  end
end
