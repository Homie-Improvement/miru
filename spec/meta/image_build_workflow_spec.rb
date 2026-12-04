# frozen_string_literal: true

require "rails_helper"
require "yaml"

# The image build workflow runs code from any pull request author, so a green
# run cannot show that it never pushes, logs in, reads secrets or gains a write
# token. These rules read the workflow file itself and name each breach.
module ImageBuildWorkflowRules
  REQUIRED_DOCKERFILE_PLATFORMS = [
    ["Dockerfile", "linux/amd64"],
    ["Dockerfile", "linux/arm64"],
    ["timekeeping/Dockerfile", "linux/amd64"],
    ["timekeeping/Dockerfile", "linux/arm64"]
  ].freeze
  # Both run with the base repository's secrets and a write token.
  PRIVILEGED_TRIGGERS = %w[pull_request_target workflow_run].freeze
  BRANCH_FILTERS = %w[branches branches-ignore].freeze
  READ_ONLY_PERMISSIONS = { "contents" => "read" }.freeze
  BUILD_ACTION = "docker/build-push-action"
  # Any action whose name, before the @ref, mentions login: docker/login-action,
  # aws-actions/amazon-ecr-login, azure/docker-login and the like.
  LOGIN_ACTION = /\A[^@]*login[^@]*@/i
  SHELL_PUSH = /\bdocker\s+(?:image\s+)?push\b|--push\b/
  # The matrix only proves coverage if every build reads its Dockerfile and
  # platform from it, rather than from a fixed value.
  BUILD_MATRIX_INPUTS = {
    "file" => /\A\$\{\{\s*matrix\.dockerfile\s*\}\}\z/,
    "platforms" => /\A\$\{\{\s*matrix\.platform\s*\}\}\z/
  }.freeze
  SHELL_LOGIN = /\bdocker\s+login\b/
  CACHE_INPUTS = %w[cache-from cache-to].freeze
  SHELL_CACHE = /--cache-(from|to)\b|type=gha/

  def image_build_workflow_problems(workflow)
    # Psych reads an unquoted `on:` key as the boolean true; a missing key raises.
    triggers = workflow.fetch(true) { workflow.fetch("on") }
    jobs = workflow.fetch("jobs")
    steps = jobs.values.flat_map { |job| job.fetch("steps", []) }

    image_build_trigger_problems(triggers) +
      image_build_permission_problems(workflow, jobs) +
      image_build_push_problems(steps) +
      image_build_login_problems(steps) +
      image_build_secret_problems(workflow) +
      image_build_cache_problems(workflow) +
      image_build_matrix_problems(jobs) +
      image_build_matrix_input_problems(steps)
  end

  def image_build_matrix_input_problems(steps)
    steps.select { |step| step["uses"].to_s.start_with?(BUILD_ACTION) }.flat_map do |step|
      inputs = step.fetch("with", {})
      BUILD_MATRIX_INPUTS.filter_map do |input, matrix_reference|
        next if inputs[input].to_s.match?(matrix_reference)

        "step #{step.fetch("name", step["uses"])} does not read #{input} from the matrix"
      end
    end
  end

  # A cache written by one pull request and read by a later run would let one
  # contributor's layers reach another run's image.
  def image_build_cache_problems(workflow)
    uses_cache = image_build_keys(workflow).intersect?(CACHE_INPUTS) ||
      image_build_strings(workflow).any? { |text| text.match?(SHELL_CACHE) }
    uses_cache ? ["the workflow imports or exports a build cache"] : []
  end

  def image_build_keys(node)
    case node
    when Hash then node.keys.map(&:to_s) + node.values.flat_map { |value| image_build_keys(value) }
    when Array then node.flat_map { |value| image_build_keys(value) }
    else []
    end
  end

  def image_build_trigger_problems(triggers)
    by_name = image_build_triggers_by_name(triggers)
    problems = []
    problems << "the workflow does not trigger on pull_request" unless by_name.key?("pull_request")
    problems.concat((by_name.keys & PRIVILEGED_TRIGGERS).map { |name| "the workflow triggers on #{name}" })
    pull_request = by_name["pull_request"]
    if pull_request.is_a?(Hash)
      problems.concat((pull_request.keys & BRANCH_FILTERS).map { |key| "pull_request has a #{key} branch filter" })
    end
    problems
  end

  def image_build_triggers_by_name(triggers)
    case triggers
    when Hash then triggers.transform_keys(&:to_s)
    else Array(triggers).to_h { |name| [name.to_s, nil] }
    end
  end

  def image_build_permission_problems(workflow, jobs)
    problems = []
    unless workflow["permissions"] == READ_ONLY_PERMISSIONS
      problems << "workflow permissions are #{workflow["permissions"].inspect}, not contents: read"
    end
    jobs.each do |job_id, job|
      next if !job.key?("permissions") || job["permissions"] == READ_ONLY_PERMISSIONS

      problems << "job #{job_id} permissions are #{job["permissions"].inspect}, not contents: read"
    end
    problems
  end

  def image_build_push_problems(steps)
    steps.filter_map do |step|
      name = step.fetch("name", step["uses"])
      if step["uses"].to_s.start_with?(BUILD_ACTION) && step.fetch("with", {})["push"] != false
        "step #{name} does not set push: false"
      elsif step["run"].to_s.match?(SHELL_PUSH)
        "step #{name} pushes an image from its script"
      end
    end
  end

  def image_build_login_problems(steps)
    steps.filter_map do |step|
      next unless step["uses"].to_s.match?(LOGIN_ACTION) || step["run"].to_s.match?(SHELL_LOGIN)

      "step #{step.fetch("name", step["uses"])} runs a registry login"
    end
  end

  def image_build_secret_problems(workflow)
    return [] unless image_build_strings(workflow).any? { |text| text.include?("secrets.") }

    ["the workflow references secrets."]
  end

  def image_build_strings(node)
    case node
    when Hash then node.flat_map { |key, value| image_build_strings(key) + image_build_strings(value) }
    when Array then node.flat_map { |value| image_build_strings(value) }
    when String then [node]
    else []
    end
  end

  def image_build_matrix_problems(jobs)
    pairs = jobs.values.flat_map { |job| Array(job.dig("strategy", "matrix", "include")) }
      .map { |entry| [entry["dockerfile"].to_s.delete_prefix("./"), entry["platform"]] }
    (REQUIRED_DOCKERFILE_PLATFORMS - pairs).map do |dockerfile, platform|
      "the matrix does not build #{dockerfile} on #{platform}"
    end
  end
end

RSpec.configure do |config|
  config.include ImageBuildWorkflowRules, file_path: %r{spec/meta/image_build_workflow_spec\.rb}
end

RSpec.describe "Image build workflow security rules" do
  it "reports no problems for the checked-in image build workflow" do
    workflow = YAML.safe_load_file(Rails.root.join(".github/workflows/image-build.yml"), aliases: true)

    expect(image_build_workflow_problems(workflow)).to eq([])
  end
end

RSpec.describe "Image build workflow login rule" do
  it "reports a problem when a job adds a registry login action" do
    workflow = YAML.safe_load_file(Rails.root.join(".github/workflows/image-build.yml"), aliases: true)
    mutated = Marshal.load(Marshal.dump(workflow))
    job = mutated.fetch("jobs").values.last

    # "It loads the workflow with `YAML.safe_load_file` and fails if any job pushes, uses a login action, references `secrets.`, or has broader permissions than `contents: read`."
    job.fetch("steps").unshift(
      "name" => "Log in",
      "uses" => "docker/login-action@dbcb813823bdd20940b903addbd779551569679f",
      "with" => { "registry" => "ghcr.io" }
    )

    expect(image_build_workflow_problems(mutated)).to include(a_string_matching(/login/i))
  end
end

RSpec.describe "Image build workflow secrets rule" do
  it "reports a problem when a secrets reference is nested in a step env value" do
    workflow = YAML.safe_load_file(Rails.root.join(".github/workflows/image-build.yml"), aliases: true)
    mutated = Marshal.load(Marshal.dump(workflow))
    step = mutated.fetch("jobs").values.last.fetch("steps").last

    # "It loads the workflow with `YAML.safe_load_file` and fails if any job pushes, uses a login action, references `secrets.`, or has broader permissions than `contents: read`."
    step["env"] = (step["env"] || {}).merge("DEPLOY_TOKEN" => "${{ secrets.RENDER_API_KEY }}")

    expect(image_build_workflow_problems(mutated)).to include(a_string_matching(/secrets/i))
  end
end

RSpec.describe "Image build workflow privileged trigger rule" do
  it "reports a problem when the triggers include pull_request_target" do
    workflow = YAML.safe_load_file(Rails.root.join(".github/workflows/image-build.yml"), aliases: true)
    mutated = Marshal.load(Marshal.dump(workflow))
    triggers = mutated.fetch(true) { mutated.fetch("on") }

    # "It also fails if the triggers include `pull_request_target` or a branch filter on `pull_request`, or if the matrix lacks either Dockerfile or either platform."
    triggers["pull_request_target"] = nil

    expect(image_build_workflow_problems(mutated)).to include(a_string_matching(/pull_request_target/))
  end
end

RSpec.describe "Image build workflow workflow_run trigger rule" do
  it "reports a problem when the triggers include workflow_run" do
    workflow = YAML.safe_load_file(Rails.root.join(".github/workflows/image-build.yml"), aliases: true)
    mutated = Marshal.load(Marshal.dump(workflow))
    triggers = mutated.fetch(true) { mutated.fetch("on") }

    # workflow_run runs with the base repository's secrets and a write token, the
    # same exposure that makes pull_request_target forbidden for this check.
    triggers["workflow_run"] = { "workflows" => ["Build application images"], "types" => ["completed"] }

    expect(image_build_workflow_problems(mutated)).to include(a_string_matching(/workflow_run/))
  end
end

RSpec.describe "Image build workflow-level permissions rule" do
  it "reports a problem when workflow permissions are write-all" do
    workflow = YAML.safe_load_file(Rails.root.join(".github/workflows/image-build.yml"), aliases: true)
    mutated = Marshal.load(Marshal.dump(workflow))

    # "It loads the workflow with `YAML.safe_load_file` and fails if any job pushes, uses a login action, references `secrets.`, or has broader permissions than `contents: read`."
    mutated["permissions"] = "write-all"

    expect(image_build_workflow_problems(mutated)).to include(a_string_matching(/permission/i))
  end
end

RSpec.describe "Image build job-level permissions rule" do
  it "reports a problem when a job adds packages write beside contents read" do
    workflow = YAML.safe_load_file(Rails.root.join(".github/workflows/image-build.yml"), aliases: true)
    mutated = Marshal.load(Marshal.dump(workflow))
    job = mutated.fetch("jobs").values.last

    # "It loads the workflow with `YAML.safe_load_file` and fails if any job pushes, uses a login action, references `secrets.`, or has broader permissions than `contents: read`."
    job["permissions"] = { "contents" => "read", "packages" => "write" }

    expect(image_build_workflow_problems(mutated)).to include(a_string_matching(/permission/i))
  end
end

RSpec.describe "Build application images workflow" do
  let(:workflow) do
    YAML.safe_load_file(Rails.root.join(".github/workflows/image-build.yml"), aliases: true)
  end

  # "It has `permissions: contents: read`, no registry login, no `secrets.` reference and no deploy step, and sets `push: false` on every build."
  it "reports a problem when a job adds a Render deploy step that reads a secret" do
    mutated = Marshal.load(Marshal.dump(workflow))
    job = mutated.fetch("jobs").values.first
    job.fetch("steps") << {
      "name" => "Trigger Render image deploys",
      "env" => { "RENDER_API_KEY" => "${{ secrets.RENDER_API_KEY }}" },
      "run" => "curl --fail-with-body -X POST -H \"Authorization: Bearer ${RENDER_API_KEY}\" https://api.render.com/v1/services/example/deploys"
    }

    expect(image_build_workflow_problems(workflow)).to eq([])
    expect(image_build_workflow_problems(mutated)).to include(a_string_matching(/secrets\./))
  end
end

RSpec.describe "Build application images workflow cache" do
  it "image build workflow exports and imports no build cache in any step" do
    workflow = YAML.safe_load_file(Rails.root.join(".github/workflows/image-build.yml"), aliases: true)

    # "Builds use no cache, so each run is clean and a pull request writes no cache a later run reads."
    expect(image_build_cache_problems(workflow)).to eq([])
  end
end

RSpec.describe "Build application images workflow persistence" do
  it "image build workflow saves nothing between runs through a cache action and pushes no build" do
    workflow = YAML.safe_load_file(Rails.root.join(".github/workflows/image-build.yml"), aliases: true)
    steps = workflow.fetch("jobs").values.flat_map { |job| job.fetch("steps", []) }
    build_steps = steps.select { |step| step["uses"].to_s.start_with?("docker/build-push-action@") }

    # "Builds use no cache, so each run is clean and a pull request writes no cache a later run reads."
    expect(steps.map { |step| step["uses"].to_s }.grep(%r{\Aactions/cache[@/]})).to be_empty

    # "It has `permissions: contents: read`, no registry login, no `secrets.` reference and no deploy step, and sets `push: false` on every build."
    expect(build_steps).not_to be_empty
    expect(build_steps.map { |step| step.fetch("with").fetch("push") }).to all(be(false))
  end
end

RSpec.describe "Build application images workflow" do
  # "It triggers on `pull_request` with no branch filter, never on `pull_request_target`."
  it "image-build.yml is named Build application images and runs on every pull request with no branch filter and never on pull_request_target" do
    workflow = YAML.safe_load_file(Rails.root.join(".github/workflows/image-build.yml"), aliases: true)
    expect(workflow.fetch("name")).to eq("Build application images")

    # Psych reads an unquoted `on:` key as the boolean true.
    triggers = workflow.fetch(true) { workflow.fetch("on") }
    trigger_names = triggers.is_a?(Hash) ? triggers.keys.map(&:to_s) : Array(triggers).map(&:to_s)

    expect(trigger_names).to include("pull_request")
    expect(trigger_names).not_to include("pull_request_target")
    expect(trigger_names).not_to include("workflow_run")

    pull_request = triggers.is_a?(Hash) ? (triggers["pull_request"] || {}) : {}
    expect(pull_request.keys).not_to include("branches", "branches-ignore")
  end
end

RSpec.describe "Build application images workflow" do
  # "It has `permissions: contents: read`, no registry login, no `secrets.` reference and no deploy step,
  # and sets `push: false` on every build."
  it "image-build.yml grants only contents read and sets a timeout on every job" do
    workflow = YAML.safe_load_file(Rails.root.join(".github/workflows/image-build.yml"), aliases: true)
    jobs = workflow.fetch("jobs")
    expect(jobs).not_to be_empty

    expect(workflow.fetch("permissions")).to eq("contents" => "read")
    jobs.each do |job_id, job|
      expect(job.fetch("permissions", { "contents" => "read" })).to eq("contents" => "read"), "job #{job_id}"
      timeout = job.fetch("timeout-minutes")
      expect(timeout).to be_a(Integer)
      expect(timeout).to be_positive
    end
  end
end

RSpec.describe "Build application images workflow" do
  # "Builds use no cache, so each run is clean and a pull request writes no cache a later run reads."
  it "image-build.yml builds without pushing, logging in, reading secrets or using a build cache" do
    path = Rails.root.join(".github/workflows/image-build.yml")
    workflow = YAML.safe_load_file(path, aliases: true)
    expect(File.read(path)).not_to include("secrets.")

    steps = workflow.fetch("jobs").values.flat_map { |job| job.fetch("steps") }
    build_steps = steps.select { |step| step["uses"].to_s.start_with?("docker/build-push-action@") }
    expect(build_steps).not_to be_empty

    build_steps.each do |step|
      inputs = step.fetch("with")
      expect(inputs.fetch("push")).to be(false)
      expect(inputs.keys).not_to include("cache-from", "cache-to")
    end

    expect(steps.map { |step| step["uses"].to_s }).not_to include(a_string_including("login-action"))
    expect(steps.map { |step| step["uses"].to_s }).to all(satisfy { |uses| uses.empty? || uses.match?(/@[0-9a-f]{40}\z/) })
  end
end

RSpec.describe "Build application images workflow" do
  # "A matrix builds `Dockerfile` and `timekeeping/Dockerfile` on linux/amd64 (`ubuntu-24.04`) and linux/arm64
  # (native `ubuntu-24.04-arm`; fall back to QEMU with the pinned `docker/setup-qemu-action` only if arm runners are unavailable)."
  it "image-build.yml matrix builds each Dockerfile on linux/amd64 and linux/arm64 runners exactly once" do
    workflow = YAML.safe_load_file(Rails.root.join(".github/workflows/image-build.yml"), aliases: true)
    matrix_jobs = workflow.fetch("jobs").values.select { |job| job.dig("strategy", "matrix") }
    expect(matrix_jobs.size).to eq(1)

    strategy = matrix_jobs.first.fetch("strategy")
    expect(strategy.fetch("fail-fast")).to be(false)

    legs = strategy.fetch("matrix").fetch("include").map do |leg|
      [leg.fetch("dockerfile").delete_prefix("./"), leg.fetch("platform"), leg.fetch("runner")]
    end

    expect(legs).to contain_exactly(
      ["Dockerfile", "linux/amd64", "ubuntu-24.04"],
      ["Dockerfile", "linux/arm64", "ubuntu-24.04-arm"],
      ["timekeeping/Dockerfile", "linux/amd64", "ubuntu-24.04"],
      ["timekeeping/Dockerfile", "linux/arm64", "ubuntu-24.04-arm"]
    )
  end
end

RSpec.describe "Build application images workflow" do
  # "Before building, write sentinels: a root `.bundle/config`, `config/master.key`, and nested
  # `timekeeping/.bundle/config` and `timekeeping/.env.local`. After loading the image, run `find` for
  # `.bundle` contents, `master.key`, `config/credentials/*.key`, `.env*` and `*.pem`, and fail if
  # `TIMEKEEPING_TEST_HOOKS` is set. Any hit fails the job."
  it "image-build.yml writes the nested sentinels and checks both image roots for leaked config, keys and the test hook switch" do
    text = File.read(Rails.root.join(".github/workflows/image-build.yml"))

    %w[.bundle/config config/master.key timekeeping/.bundle/config timekeeping/.env.local].each do |sentinel|
      expect(text).to include(sentinel)
    end

    %w[/rails /app].each { |image_root| expect(text).to include(image_root) }
    expect(text).to include("--entrypoint sh")
    expect(text).to include("find ")
    expect(text).to include('-path "*/.bundle/*"')
    expect(text).to include("-name master.key")
    expect(text).to match(%r{-path "\*/(config/)?credentials/\*\.key"})
    expect(text).to include('-name ".env*"')
    expect(text).to include('-name "*.pem"')
    expect(text).to include("TIMEKEEPING_TEST_HOOKS")
    expect(text).to include("exit 1")
  end
end

RSpec.describe "Build application images workflow" do
  # "Move the `build-timekeeping` job and its sentinel leak check out of `.github/workflows/docker-build.yml`
  # into the new workflow. Leave the rest of `docker-build.yml` (its push and Render deploy job) unchanged and disabled."
  it "docker-build.yml no longer builds Timekeeping and keeps its build-and-push job" do
    docker_build = YAML.safe_load_file(Rails.root.join(".github/workflows/docker-build.yml"), aliases: true)
    jobs = docker_build.fetch("jobs")

    expect(jobs.keys).to eq(["build-and-push"])
    expect(File.read(Rails.root.join(".github/workflows/docker-build.yml"))).not_to include("timekeeping/Dockerfile")
  end
end

RSpec.describe "Build application images workflow" do
  it "monolith Dockerfile is built on a native linux/arm64 leg and its lock, gems copy and Bundler pin let bundle install run there" do
    workflow = YAML.safe_load_file(Rails.root.join(".github/workflows/image-build.yml"), aliases: true)
    legs = workflow.fetch("jobs").values.flat_map { |job| Array(job.dig("strategy", "matrix", "include")) }
    arm_legs = legs.select do |leg|
      leg["dockerfile"].to_s.delete_prefix("./") == "Dockerfile" && leg["platform"] == "linux/arm64"
    end
    # "linux/arm64 (native `ubuntu-24.04-arm`; fall back to QEMU ... only if arm runners are unavailable)"
    expect(arm_legs.pluck("runner")).to eq(["ubuntu-24.04-arm"])

    # "Add `aarch64-linux` to the root `Gemfile.lock` with `bundle lock --add-platform aarch64-linux`"
    lock = Rails.root.join("Gemfile.lock").read
    platforms = lock[/^PLATFORMS\n((?:  .+\n)+)/, 1].to_s.split.map(&:strip)
    expect(platforms).to include("aarch64-linux")
    expect(lock[/^BUNDLED WITH\n\s+(\S+)/, 1]).to eq("4.0.3")

    dockerfile = Rails.root.join("Dockerfile").read
    # "Pin `gem install -N bundler -v 4.0.3` in the base stage"
    expect(dockerfile).to include("gem install -N bundler -v 4.0.3")
    # "copy the whole `gems` directory before `bundle install` in both the development and build stages"
    stages = dockerfile.split(/^FROM /).select { |stage| stage.include?("bundle install") }
    expect(stages.size).to be >= 2
    stages.each do |stage|
      copy_at = stage =~ %r{^COPY\s+(?:--\S+\s+)*\.?/?gems/?\s+\S*gems/?\s*$}
      expect(copy_at).not_to be_nil, "stage #{stage.lines.first.strip} does not copy the whole gems directory"
      expect(copy_at).to be < stage.index("bundle install")
    end
  end
end

RSpec.describe "Build application images workflow" do
  it "monolith Dockerfile is built on a linux/amd64 leg and its lock still lists x86_64-linux" do
    workflow = YAML.safe_load_file(Rails.root.join(".github/workflows/image-build.yml"), aliases: true)
    legs = workflow.fetch("jobs").values.flat_map { |job| Array(job.dig("strategy", "matrix", "include")) }
    amd_legs = legs.select do |leg|
      leg["dockerfile"].to_s.delete_prefix("./") == "Dockerfile" && leg["platform"] == "linux/amd64"
    end
    # "A matrix builds `Dockerfile` and `timekeeping/Dockerfile` on linux/amd64 (`ubuntu-24.04`)"
    expect(amd_legs.pluck("runner")).to eq(["ubuntu-24.04"])

    platforms = Rails.root.join("Gemfile.lock").read[/^PLATFORMS\n((?:  .+\n)+)/, 1].to_s.split.map(&:strip)
    expect(platforms).to include("x86_64-linux", "aarch64-linux")
  end
end

RSpec.describe "Build application images workflow" do
  it "Timekeeping Dockerfile is built on a native linux/arm64 leg and a linux/amd64 leg and its lock lists both platforms" do
    workflow = YAML.safe_load_file(Rails.root.join(".github/workflows/image-build.yml"), aliases: true)
    legs = workflow.fetch("jobs").values.flat_map { |job| Array(job.dig("strategy", "matrix", "include")) }
    timekeeping_legs = legs.select { |leg| leg["dockerfile"].to_s.delete_prefix("./") == "timekeeping/Dockerfile" }
    runners_by_platform = timekeeping_legs.group_by { |leg| leg["platform"] }.transform_values { |ls| ls.map { |l| l["runner"] } }
    # "the Timekeeping image (`timekeeping/Dockerfile`) both build on linux/arm64 and on linux/amd64"
    expect(runners_by_platform).to eq("linux/amd64" => ["ubuntu-24.04"], "linux/arm64" => ["ubuntu-24.04-arm"])

    platforms = Rails.root.join("timekeeping/Gemfile.lock").read[/^PLATFORMS\n((?:  .+\n)+)/, 1].to_s.split.map(&:strip)
    expect(platforms).to include("aarch64-linux")
    expect(platforms.any? { |platform| platform.start_with?("x86_64-linux") }).to be(true)
  end
end

RSpec.describe "Build application images workflow" do
  it "image-build.yml fails the check when any one build leg fails" do
    workflow = YAML.safe_load_file(Rails.root.join(".github/workflows/image-build.yml"), aliases: true)
    build_jobs = workflow.fetch("jobs").values.select { |job| job.dig("strategy", "matrix", "include") }
    expect(build_jobs).not_to be_empty

    build_jobs.each do |job|
      # "A check on every pull request builds both images (no push, no deploy) and fails when either build fails."
      expect(job["continue-on-error"]).to be_nil.or(be(false))
      # One red leg must not cancel the others and hide whether they also fail.
      expect(job.fetch("strategy").fetch("fail-fast")).to be(false)

      build_steps = job.fetch("steps").select { |step| step["uses"].to_s.start_with?("docker/build-push-action@") }
      expect(build_steps.size).to eq(1)
      job.fetch("steps").each do |step|
        expect(step["continue-on-error"]).to be_nil.or(be(false))
        expect(step["if"].to_s).not_to match(/always\(\)|failure\(\)/) if step.equal?(build_steps.first)
      end
    end
  end
end

RSpec.describe "image build workflow guard against a late push" do
  it "reports a push when only the last build step of the last job pushes" do
    workflow = YAML.safe_load_file(Rails.root.join(".github/workflows/image-build.yml"), aliases: true)
    mutated = Marshal.load(Marshal.dump(workflow))
    last_job = mutated.fetch("jobs").values.last
    last_build_step = last_job.fetch("steps").reverse.find do |step|
      step.fetch("uses", "").start_with?("docker/build-push-action")
    end
    expect(last_build_step).not_to be_nil

    # The spec "fails if any job pushes", so a push hidden in the last step of the last job must still be caught.
    last_build_step.fetch("with")["push"] = true

    expect(image_build_workflow_problems(workflow)).to be_empty
    expect(image_build_workflow_problems(mutated)).to include(a_string_matching(/push/i))
  end
end

RSpec.describe "image build workflow guard against a dropped matrix pair" do
  it "reports a missing pair when Timekeeping arm64 is dropped but both values still appear elsewhere" do
    workflow = YAML.safe_load_file(Rails.root.join(".github/workflows/image-build.yml"), aliases: true)
    mutated = Marshal.load(Marshal.dump(workflow))
    include_list = mutated.fetch("jobs").values.first.fetch("strategy").fetch("matrix").fetch("include")
    include_list.reject! do |entry|
      entry.fetch("dockerfile").include?("timekeeping/Dockerfile") && entry.fetch("platform") == "linux/arm64"
    end

    # "timekeeping/Dockerfile" still builds on amd64 and "linux/arm64" still builds the monolith,
    # so only a check of every Dockerfile and platform pair catches this.
    expect(include_list.map { |entry| entry.fetch("dockerfile") }).to include(a_string_including("timekeeping/Dockerfile"))
    expect(include_list.map { |entry| entry.fetch("platform") }).to include("linux/arm64")
    expect(image_build_workflow_problems(mutated)).not_to be_empty
  end
end

RSpec.describe "image build workflow guard against a quoted on key" do
  it "reports pull_request_target even when the triggers sit under a string on key" do
    workflow = YAML.safe_load_file(Rails.root.join(".github/workflows/image-build.yml"), aliases: true)
    mutated = Marshal.load(Marshal.dump(workflow))
    triggers = mutated.delete(true) || mutated.delete("on")
    expect(triggers).to be_a(Hash)

    # A quoted "on:" loads as the string key, not true; the trigger check must not pass just because it read the other key.
    mutated["on"] = triggers.merge("pull_request_target" => nil)

    expect(image_build_workflow_problems(mutated)).to include(a_string_matching(/pull_request_target/))
  end
end

RSpec.describe "image build workflow guard against an ignore-style branch filter" do
  it "reports a branches-ignore filter on pull_request" do
    workflow = YAML.safe_load_file(Rails.root.join(".github/workflows/image-build.yml"), aliases: true)
    mutated = Marshal.load(Marshal.dump(workflow))
    triggers = mutated.fetch(true) { mutated.fetch("on") }

    # "It triggers on `pull_request` with no branch filter"; branches-ignore narrows which pull requests run just as branches does.
    triggers["pull_request"] = (triggers["pull_request"] || {}).merge("branches-ignore" => ["release/**"])

    expect(image_build_workflow_problems(mutated)).to include(a_string_matching(/branch/i))
  end
end

RSpec.describe "image build workflow guard against a late login step" do
  it "reports a login action added as a later step without touching the first job steps" do
    workflow = YAML.safe_load_file(Rails.root.join(".github/workflows/image-build.yml"), aliases: true)
    mutated = Marshal.load(Marshal.dump(workflow))
    mutated.fetch("jobs").values.last.fetch("steps") << {
      "name" => "Log in",
      "uses" => "docker/login-action@dbcb813823bdd20940b903addbd779551569679f",
      "with" => { "registry" => "ghcr.io" }
    }

    # The spec fails if any job "uses a login action", wherever the step sits.
    expect(image_build_workflow_problems(mutated)).to include(a_string_matching(/login/i))
  end
end

RSpec.describe "Build application images workflow" do
  # "It also fails if the triggers include `pull_request_target` or a branch filter on `pull_request`,
  # or if the matrix lacks either Dockerfile or either platform."
  it "reports a missing Dockerfile when every timekeeping/Dockerfile matrix entry is removed" do
    workflow = YAML.safe_load_file(Rails.root.join(".github/workflows/image-build.yml"), aliases: true)
    mutated = Marshal.load(Marshal.dump(workflow))
    matrix_jobs = mutated.fetch("jobs").values.select { |job| job.dig("strategy", "matrix", "include") }
    expect(matrix_jobs).not_to be_empty

    matrix_jobs.each do |job|
      job.dig("strategy", "matrix", "include").reject! { |entry| entry["dockerfile"].to_s.include?("timekeeping/Dockerfile") }
    end

    expect(image_build_workflow_problems(workflow)).to eq([])
    expect(image_build_workflow_problems(mutated)).to include(a_string_including("timekeeping/Dockerfile"))
  end
end

RSpec.describe "Build application images workflow" do
  # "It also fails if the triggers include `pull_request_target` or a branch filter on `pull_request`,
  # or if the matrix lacks either Dockerfile or either platform."
  it "reports a missing platform when every linux/arm64 matrix entry is removed" do
    workflow = YAML.safe_load_file(Rails.root.join(".github/workflows/image-build.yml"), aliases: true)
    mutated = Marshal.load(Marshal.dump(workflow))
    matrix_jobs = mutated.fetch("jobs").values.select { |job| job.dig("strategy", "matrix", "include") }
    expect(matrix_jobs).not_to be_empty

    matrix_jobs.each do |job|
      job.dig("strategy", "matrix", "include").reject! { |entry| entry["platform"] == "linux/arm64" }
    end

    expect(image_build_workflow_problems(workflow)).to eq([])
    expect(image_build_workflow_problems(mutated)).to include(a_string_including("linux/arm64"))
  end
end

RSpec.describe "image build workflow trigger and permission edges" do
  let(:workflow) do
    YAML.safe_load_file(Rails.root.join(".github/workflows/image-build.yml"), aliases: true)
  end
  let(:mutated) { Marshal.load(Marshal.dump(workflow)) }
  let(:triggers) { mutated.fetch(true) { mutated.fetch("on") } }
  let(:build_step) do
    mutated.fetch("jobs").values.first.fetch("steps").find { |step| step["uses"].to_s.start_with?("docker/build-push-action") }
  end

  it "reports a problem when the pull_request trigger is removed" do
    triggers.delete("pull_request")
    triggers["workflow_dispatch"] = nil

    expect(image_build_workflow_problems(mutated)).to include("the workflow does not trigger on pull_request")
  end

  it "accepts a harmless extra workflow_dispatch trigger" do
    triggers["workflow_dispatch"] = nil

    expect(image_build_workflow_problems(mutated)).to eq([])
  end

  it "reports a branches filter on pull_request" do
    triggers["pull_request"] = { "branches" => ["main"] }

    expect(image_build_workflow_problems(mutated)).to include("pull_request has a branches branch filter")
  end

  it "reports contents write at workflow level" do
    mutated["permissions"] = { "contents" => "write" }

    expect(image_build_workflow_problems(mutated)).to include(a_string_matching(/workflow permissions/))
  end

  it "reports a secrets reference inside a step's with inputs" do
    build_step.fetch("with")["build-args"] = "TOKEN=${{ secrets.NPM_TOKEN }}"

    expect(image_build_workflow_problems(mutated)).to include("the workflow references secrets.")
  end

  it "reports a build step that leaves push unset" do
    build_step.fetch("with").delete("push")

    expect(image_build_workflow_problems(mutated)).to include(a_string_matching(/push: false/))
  end

  it "raises when the workflow has no on key at all" do
    mutated.delete(true)
    mutated.delete("on")

    expect { image_build_workflow_problems(mutated) }.to raise_error(KeyError)
  end

  it "reports a build step that exports a GitHub Actions build cache" do
    build_step.fetch("with")["cache-to"] = "type=gha,mode=max"

    expect(image_build_workflow_problems(mutated)).to include("the workflow imports or exports a build cache")
  end

  it "reports a script that pushes with docker image push" do
    mutated.fetch("jobs").values.first.fetch("steps") << { "name" => "Publish image", "run" => "docker image push miru:ci" }

    expect(image_build_workflow_problems(mutated)).to include("step Publish image pushes an image from its script")
  end

  it "reports a build step whose file is fixed instead of read from the matrix" do
    build_step.fetch("with")["file"] = "Dockerfile"

    expect(image_build_workflow_problems(mutated)).to include(a_string_matching(/does not read file from the matrix/))
  end

  it "reports a build step whose platforms are fixed instead of read from the matrix" do
    build_step.fetch("with")["platforms"] = "linux/amd64"

    expect(image_build_workflow_problems(mutated)).to include(a_string_matching(/does not read platforms from the matrix/))
  end
end

RSpec.describe "image build workflow leak sentinels and ignore rules" do
  # Each kind of local file the leak check covers, at the root and nested under
  # timekeeping/, including keys outside config/ that only the any-depth rules catch.
  let(:expected_image_build_sentinels) do
    %w[
      .bundle/config .env.local config/master.key config/credentials/ci.key ci.pem
      timekeeping/.bundle/config timekeeping/.env.local timekeeping/config/master.key
      timekeeping/master.key timekeeping/credentials/ci.key timekeeping/ci.pem
    ]
  end

  it "writes exactly the full set of sentinel files before building" do
    workflow = YAML.safe_load_file(Rails.root.join(".github/workflows/image-build.yml"), aliases: true)
    steps = workflow.fetch("jobs").values.flat_map { |job| job.fetch("steps") }
    sentinel_script = steps.find { |step| step["name"].to_s.start_with?("Write sentinel") }.fetch("run")
    listed = sentinel_script[/for sentinel in (.*?); do/m, 1].to_s.split(/[\s\\]+/).reject(&:empty?)

    expect(listed).to match_array(expected_image_build_sentinels)
  end

  it "keeps master.key and credentials keys out of both images at any depth" do
    %w[.dockerignore timekeeping/Dockerfile.dockerignore].each do |ignore_file|
      rules = Rails.root.join(ignore_file).read.lines.map(&:strip)

      expect(rules).to include("**/master.key", "**/credentials/*.key", "**/.bundle", "**/.env*", "**/*.pem"), ignore_file
    end
  end
end
