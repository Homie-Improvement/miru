# frozen_string_literal: true

require "rails_helper"
require "tmpdir"
require Rails.root.join("lib", "timekeeping_demo", "image_builder").to_s

RSpec.describe TimekeepingDemo::ImageBuilder do
  it "build rebuilds miru-timekeeping:demo from timekeeping/Dockerfile and answers the ID from a single image inspect" do
    calls = []
    ids = ["sha256:first", "sha256:replaced"]
    runner = lambda do |*args, **|
      argv = args.flatten.map(&:to_s)
      calls << argv
      argv.include?("inspect") ? "#{ids.shift}\n" : ""
    end

    image_id = described_class.new(root: Rails.root.to_s, runner:).build(:timekeeping)

    # "Right after the build, it resolves the tag once to its image ID with `docker image inspect`."
    expect(image_id).to eq("sha256:first")
    builds = calls.select { |argv| argv.include?("build") }
    inspects = calls.select { |argv| argv.include?("inspect") }
    expect(builds.size).to eq(1)
    expect(inspects.size).to eq(1)
    expect(calls.index(builds.first)).to be < calls.index(inspects.first)
    # "`miru-monolith:demo` from `Dockerfile`, `miru-timekeeping:demo` from `timekeeping/Dockerfile`."
    expect(builds.first).to include("timekeeping/Dockerfile", "miru-timekeeping:demo")
    expect(inspects.first).to include("miru-timekeeping:demo")
  end

  describe "the docker commands" do
    def image_builder_recording_runner(calls, answers)
      lambda do |*argv, chdir:|
        calls << { argv:, chdir: }
        answers.fetch(argv[1]).call
      end
    end

    it "builds miru-monolith:demo from the development stage of Dockerfile with the checkout as context, then inspects that tag" do
      calls = []
      runner = image_builder_recording_runner(calls, "build" => -> { "" }, "image" => -> { "sha256:monolith\n" })

      image_id = described_class.new(root: "/checkout", runner:).build(:monolith)

      expect(image_id).to eq("sha256:monolith")
      expect(calls.pluck(:argv)).to eq(
        [
          %w[docker build -f Dockerfile --target development -t miru-monolith:demo .],
          ["docker", "image", "inspect", "--format", "{{.Id}}", "miru-monolith:demo"]
        ]
      )
      expect(calls.pluck(:chdir).uniq).to eq(["/checkout"])
    end

    it "raises BuildFailed and never inspects when the build fails" do
      calls = []
      runner = image_builder_recording_runner(calls, "build" => -> { }, "image" => -> { "sha256:stale\n" })

      expect { described_class.new(root: "/checkout", runner:).build(:timekeeping) }
        .to raise_error(described_class::BuildFailed, /timekeeping/)
      expect(calls.map { |call| call[:argv][1] }).to eq(["build"])
    end

    it "runs docker with exactly docker_env when no runner is given, not the launcher's own environment" do
      Dir.mktmpdir("image-builder-docker-env") do |dir|
        log = File.join(dir, "calls")
        File.write(File.join(dir, "docker"), <<~SH)
          #!/bin/sh
          echo "$1 ${DOCKER_HOST:-unset} ${IMAGE_BUILDER_AMBIENT:-unset}" >> #{log}
          if [ "$1" = image ]; then echo sha256:selected; fi
        SH
        File.chmod(0o755, File.join(dir, "docker"))
        docker_env = { "PATH" => "#{dir}:/usr/bin:/bin", "DOCKER_HOST" => "unix:///selected.sock" }

        ambient = { "DOCKER_HOST" => "unix:///ambient.sock", "IMAGE_BUILDER_AMBIENT" => "leaked" }
        saved = ENV.to_h.slice(*ambient.keys)
        begin
          ENV.update(ambient)
          image_id = described_class.new(root: dir, docker_env:).build(:timekeeping)
        ensure
          ambient.each_key { |key| saved.key?(key) ? ENV[key] = saved[key] : ENV.delete(key) }
        end

        expect(image_id).to eq("sha256:selected")
        expect(File.readlines(log, chomp: true))
          .to eq(["build unix:///selected.sock unset", "image unix:///selected.sock unset"])
      end
    end

    it "raises BuildFailed when the inspect fails or answers no ID" do
      [-> { }, -> { "\n" }].each do |inspect_answer|
        runner = image_builder_recording_runner([], "build" => -> { "" }, "image" => inspect_answer)

        expect { described_class.new(root: "/checkout", runner:).build(:monolith) }
          .to raise_error(described_class::BuildFailed, /monolith/)
      end
    end
  end
end
