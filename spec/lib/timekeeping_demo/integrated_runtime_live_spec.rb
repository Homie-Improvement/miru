# frozen_string_literal: true

require "rails_helper"
require "json"
require "net/http"
require "securerandom"

RSpec.describe IntegratedRuntime, "against the live demo runtime" do
  it "the started Timekeeping app answers 200 to a metrics request with the harness service token and every group is gone after the run" do
    # "Live tests skip unless `TIMEKEEPING_LIVE=1`."
    skip "Set TIMEKEEPING_LIVE=1 to start the demo runtime" unless ENV["TIMEKEEPING_LIVE"] == "1"

    WebMock.disable_net_connect!(allow_localhost: true)
    groups = nil
    described_class.run(root: Rails.root.to_s, env: ENV.to_h) do |runtime|
      groups = runtime.process_groups
      uri = URI.join(runtime.timekeeping_url, "/internal/v1/metrics")
      request = Net::HTTP::Get.new(uri)
      request["Authorization"] = "Bearer #{runtime.credentials.service_token}"
      response = Net::HTTP.start(uri.host, uri.port, open_timeout: 5, read_timeout: 30) { |http| http.request(request) }

      # "`GET /internal/v1/metrics` from the test process, with the harness token as Bearer, gets 200."
      expect(response.code).to eq("200")
    end

    # "After `stop!`, no recorded group is alive: `Process.kill(0, -pgid)` raises `Errno::ESRCH`."
    recorded = described_class.parse_groups(File.read(Rails.root.join("tmp", "timekeeping-demo", "process_groups")))
    expect(recorded).not_to be_empty
    (Array(groups) | recorded).each do |pgid|
      expect { Process.kill(0, -pgid) }.to raise_error(Errno::ESRCH)
    end
    containers = described_class.recorded_containers(Rails.root.to_s)
    expect(containers).not_to be_empty
    expect(described_class.running_containers(containers, env: ENV.to_h)).to eq([])
  end
end

RSpec.describe "IntegratedRuntime against the real bin/timekeeping-demo up" do
  # "`IntegratedRuntime.start(root:, env:)` returns a runtime with `monolith_url`, `timekeeping_url`, `credentials`, `process_groups` and an idempotent `stop!`."
  it "start returns a runtime with both urls, the credentials and its process groups, and stop! can be called twice" do
    # "Live tests skip unless `TIMEKEEPING_LIVE=1`. They live in spec/lib/timekeeping_demo."
    skip "Set TIMEKEEPING_LIVE=1 to start the real demo runtime" unless ENV["TIMEKEEPING_LIVE"] == "1"

    runtime = IntegratedRuntime.start(root: Rails.root.to_s, env: ENV.to_h)
    groups = []
    containers = []
    begin
      expect(runtime.monolith_url).to match(%r{\Ahttp://127\.0\.0\.1:\d+\z})
      expect(runtime.timekeeping_url).to match(%r{\Ahttp://127\.0\.0\.1:\d+\z})
      expect(runtime.monolith_url == runtime.timekeeping_url).to be(false)
      expect(runtime.credentials).to be_a(TimekeepingDemo::Credentials)
      groups = runtime.process_groups.to_a
      expect(groups).not_to be_empty
      expect(groups.all? { |group| group.is_a?(Integer) && group > 1 }).to be(true)
      # The applications run as containers, so the launcher's group alone is not the runtime.
      containers = runtime.containers
      expect(containers.size).to be > 1
    ensure
      runtime.stop!
    end

    expect { runtime.stop! }.not_to raise_error
    alive = groups.select do |group|
      Process.kill(0, -group)
      true
    rescue Errno::ESRCH
      false
    end
    expect(alive).to be_empty
    expect(IntegratedRuntime.running_containers(containers, env: ENV.to_h)).to eq([])
  end
end

RSpec.describe "IntegratedRuntime example hooks" do
  # "Examples tagged `:integrated_runtime` start the runtime in a `before(:each)` hook registered after the cleaner and owner-state hooks. They stop it in a `config.after` hook, which runs before the cleaners' `append_after` resets."
  it "an example tagged integrated_runtime runs with the runtime started and the owner state applied, and the runtime is stopped after it" do
    skip "Set TIMEKEEPING_LIVE=1 to start the real demo runtime" unless ENV["TIMEKEEPING_LIVE"] == "1"

    root = Rails.root.to_s
    seen = {}
    inner = RSpec::Core::ExampleGroup.describe("tagged inner group", :integrated_runtime) do
      it "sees a running runtime" do
        seen[:refused_while_running] =
          begin
            IntegratedRuntime.refuse_if_running!(root:)
            false
          rescue IntegratedRuntime::BootError
            true
          end
        seen[:owner_state_kept] = TimekeepingOwnership.current.generation ==
                                  TimekeepingOwnerState.fetch(TimekeepingOwnerState.current).fetch(:generation)
      end
    end
    passed = inner.run(RSpec::Core::NullReporter)
    RSpec.world.example_groups.delete(inner)

    expect(passed).to be(true)
    expect(seen[:refused_while_running]).to be(true)
    expect(seen[:owner_state_kept]).to be(true)
    expect(IntegratedRuntime.refuse_if_running!(root:)).to be_nil
  end
end

RSpec.describe "IntegratedRuntime entry writes", :without_transaction do
  # "After reset in the timekeeping state, a real entry write to the started Timekeeping app succeeds. Use the route from spec/support/timekeeping/client.rb."
  it "after reset in the timekeeping state a real entry write to the started Timekeeping app succeeds" do
    skip "Set TIMEKEEPING_LIVE=1 to start the real demo runtime" unless ENV["TIMEKEEPING_LIVE"] == "1"

    TimekeepingOwnerState.apply!("timekeeping")
    company = create(:company)
    user = create(:user)
    create(:employment, company:, user:)
    user.add_role(:owner, company)
    project = create(:project, client: create(:client, company:))

    IntegratedRuntime.run(root: Rails.root.to_s, env: ENV.to_h, owner_state: "timekeeping") do |runtime|
      private_key = OpenSSL::PKey::RSA.new(runtime.credentials.private_key_pem)
      token = Timekeeping::UserToken.mint(user:, company:, project_ids: [project.id], private_key:)
      post = Net::HTTP::Post.new(URI.join(runtime.timekeeping_url, "/v1/companies/#{company.id}/entries"))
      post["Authorization"] = "Bearer #{token}"
      post["Content-Type"] = "application/json"
      post["Ownership-Generation"] = TimekeepingOwnerState.fetch("timekeeping").fetch(:admission_generation).to_s
      post["Idempotency-Key"] = SecureRandom.uuid
      post.body = JSON.generate("project_id" => project.id, "work_date" => Date.current.iso8601, "duration" => 45.0,
                                "note" => "Integrated runtime write", "source" => "manual", "source_metadata" => {})
      uri = post.uri
      response = Net::HTTP.start(uri.host, uri.port, open_timeout: 5, read_timeout: 30) { |http| http.request(post) }

      expect(response).to be_a(Net::HTTPSuccess)
    end
  end
end

RSpec.describe "IntegratedRuntime against the real demo runtime" do
  # "A failed example still kills the process group, including every app group the supervisor started, even when the launcher died before readiness"
  it "run leaves no launcher or recorded app group alive when the inner block fails" do
    skip "Set TIMEKEEPING_LIVE=1 to start the real demo runtime" unless ENV["TIMEKEEPING_LIVE"] == "1"

    groups_file = Rails.root.join("tmp", "timekeeping-demo", "process_groups").to_s
    recorded = []
    containers = []
    expect do
      IntegratedRuntime.run(root: Rails.root.to_s, env: ENV.to_h) do |runtime|
        recorded = (runtime.process_groups + IntegratedRuntime.parse_groups(File.read(groups_file))).uniq
        containers = runtime.containers
        raise "inner example failed"
      end
    end.to raise_error(RuntimeError, "inner example failed")

    # The launcher group alone would not prove the app containers were stopped.
    expect(containers.size).to be > 1
    expect(IntegratedRuntime.running_containers(containers, env: ENV.to_h)).to eq([])
    recorded.each do |pgid|
      expect { Process.kill(0, -pgid) }.to raise_error(Errno::ESRCH)
    end
  end
end

RSpec.describe "IntegratedRuntime live teardown and secrecy" do
  let(:live_runtime_root) { Rails.root.to_s }
  let(:live_runtime_groups_file) { Rails.root.join("tmp", "timekeeping-demo", "process_groups").to_s }

  before do
    skip "Set TIMEKEEPING_LIVE=1 to start the real demo runtime" unless ENV["TIMEKEEPING_LIVE"] == "1"

    WebMock.disable_net_connect!(allow_localhost: true)
  end

  # Every recorded name except the db:prepare containers, which --rm has
  # removed by the time the app containers start.
  def live_runtime_app_containers
    IntegratedRuntime.recorded_containers(live_runtime_root)
                     .reject { |name| name.end_with?(TimekeepingDemo::RuntimePlan::PREPARE_SUFFIX) }
  end

  def live_runtime_containers_running(names)
    IntegratedRuntime.running_containers(names, env: ENV.to_h)
  end

  def live_runtime_group_gone?(pgid)
    Process.kill(0, -pgid)
    false
  rescue Errno::ESRCH
    true
  end

  def live_runtime_metrics_status(runtime)
    uri = URI.join(runtime.timekeeping_url, "/internal/v1/metrics")
    request = Net::HTTP::Get.new(uri)
    request["Authorization"] = "Bearer #{runtime.credentials.service_token}"
    Net::HTTP.start(uri.host, uri.port, open_timeout: 5, read_timeout: 30) { |http| http.request(request) }.code
  end

  # "Kill the launcher with KILL before readiness. After `stop!`, no recorded group is alive: `Process.kill(0, -pgid)` raises `Errno::ESRCH`."
  it "start stops every recorded app container when the launcher is killed with KILL before the runtime is ready" do
    # start empties the containers file before it launches, so the killer
    # waits only for containers recorded by this start.
    runtime = nil
    killer = Thread.new do
      # A recorded name alone does not mean its container started: the
      # supervisor records each name before it runs the container. So the
      # killer waits until one app container is actually running, and kills
      # nothing if none runs before the deadline.
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + IntegratedRuntime::BOOT_TIMEOUT_SECONDS
      running = []
      until running.any? || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
        running = live_runtime_containers_running(live_runtime_app_containers)
        sleep 0.05 if running.empty?
      end
      next nil if running.empty?

      # The harness records the launcher's group as soon as it starts it.
      launcher = IntegratedRuntime.parse_groups(File.read(live_runtime_groups_file)).last
      Process.kill("KILL", -launcher)
      { launcher:, running: }
    end

    expect { runtime = IntegratedRuntime.start(root: live_runtime_root, env: ENV.to_h) }
      .to raise_error(IntegratedRuntime::BootError, /launcher exited before the runtime was ready/)
    killed = killer.value

    # Proves an app container was running when the launcher died, and that it is gone afterwards.
    expect(killed).not_to be_nil, "no app container was running before the boot deadline"
    expect(killed.fetch(:running)).not_to be_empty
    expect(live_runtime_group_gone?(killed.fetch(:launcher))).to be(true)
    expect(live_runtime_containers_running(killed.fetch(:running))).to eq([])
    expect(live_runtime_containers_running(IntegratedRuntime.recorded_containers(live_runtime_root))).to eq([])
  ensure
    killer&.kill
    runtime&.stop!
  end

  # "A failing inner example leaves no launcher or app group alive."
  it "a failing example tagged integrated_runtime leaves no launcher or recorded app container alive" do
    recorded = []
    containers = []
    inner = RSpec::Core::ExampleGroup.describe("failing tagged inner group", :integrated_runtime) do
      it "fails while the runtime runs" do
        recorded = (@integrated_runtime.process_groups +
                    IntegratedRuntime.recorded_groups(Rails.root.to_s)).uniq
        containers = @integrated_runtime.containers
        raise "inner example failed"
      end
    end
    passed = inner.run(RSpec::Core::NullReporter)
    RSpec.world.example_groups.delete(inner)

    expect(passed).to be(false)
    # The launcher group alone would not prove the app containers were stopped by the hooks.
    expect(containers.size).to be > 1
    expect(live_runtime_containers_running(containers)).to eq([])
    expect(recorded.all? { |pgid| live_runtime_group_gone?(pgid) }).to be(true)
  end

  # "versions.json, the captured stdout and stderr, and the runtime output hold none of the values."
  it "versions.json, the runtime output, the groups file and the containers file hold none of the harness credential values" do
    values = []
    outputs = {}
    log = nil
    IntegratedRuntime.run(root: live_runtime_root, env: ENV.to_h) do |runtime|
      credentials = runtime.credentials
      values = [credentials.private_key_pem, credentials.public_key_pem, credentials.service_token]
      # The launcher's combined stdout and stderr. stop! deletes it, so the
      # deletion is held back to read what the shutdown wrote as well.
      log = runtime.instance_variable_get(:@log)
      allow(log).to receive(:close!)
    end
    outputs[:runtime_output] = File.read(log.path)
    log.close
    log.unlink
    outputs[:versions] = File.read(Rails.root.join("tmp", "timekeeping-demo", "versions.json"))
    outputs[:process_groups] = File.read(live_runtime_groups_file)
    outputs[:containers] = File.read(File.join(live_runtime_root, IntegratedRuntime::CONTAINERS_FILE))

    expect(values.all? { |value| value.is_a?(String) && !value.empty? }).to be(true)
    leaks = outputs.transform_values { |text| values.any? { |value| text.include?(value) } }
    expect(leaks).to eq(runtime_output: false, versions: false, process_groups: false, containers: false)
  end

  it "a second start is ready after a runtime whose launcher and containers were all killed with KILL" do
    first = IntegratedRuntime.start(root: live_runtime_root, env: ENV.to_h)
    begin
      first.process_groups.each { |pgid| IntegratedRuntime.kill_group(pgid) }
      IntegratedRuntime.kill_containers(first.containers, env: ENV.to_h)
    ensure
      first.stop!
    end

    second = IntegratedRuntime.start(root: live_runtime_root, env: ENV.to_h)
    begin
      expect(live_runtime_metrics_status(second)).to eq("200")
    ensure
      second.stop!
    end
  end
end
