# frozen_string_literal: true

require "open3"

module TimekeepingDemo
  # Builds one demo application's image and resolves its tag to an image ID,
  # once, right after the build. Every container of that application then
  # starts by this ID, so a tag rebuilt mid-launch cannot split the
  # application across two images or make the recorded version differ from
  # what runs.
  class ImageBuilder
    class BuildFailed < StandardError; end

    # dockerfile: relative to the checkout root, which is the build context of
    # both images.
    # target: the Dockerfile stage to build; without one, the final stage.
    # The monolith's final stage leaves out the development and test gems,
    # but the demo runs it in development or test, whose settings need them
    # (development mail goes through letter_opener), so it builds the
    # development stage, which installs every gem group.
    IMAGES = {
      monolith: { tag: "miru-monolith:demo", dockerfile: "Dockerfile", target: "development" },
      timekeeping: { tag: "miru-timekeeping:demo", dockerfile: "timekeeping/Dockerfile" }
    }.freeze
    BUILD_CONTEXT = "."
    IMAGE_ID_FORMAT = "{{.Id}}"

    # runner: called with a docker argv and chdir:, answers the command's
    # standard output, or nil when the command failed. The default runs docker
    # through Open3 with exactly docker_env, so a launcher passes the same
    # Docker client settings it gives its containers' clients, and the image
    # is built on the daemon that later runs it.
    def initialize(root:, docker_env: ENV.to_h, runner: nil)
      @root = root
      @runner = runner || ->(*argv, chdir:) { run_docker(docker_env, argv, chdir:) }
    end

    # Answers the image ID, such as "sha256:...". Raises BuildFailed when the
    # build or the inspect fails. The messages name the application only: the
    # build output is not repeated, so nothing it prints reaches the caller's
    # logs a second time.
    def build(app)
      image = IMAGES.fetch(app)
      tag = image.fetch(:tag)
      target = image.key?(:target) ? ["--target", image.fetch(:target)] : []
      unless run("build", "-f", image.fetch(:dockerfile), *target, "-t", tag, BUILD_CONTEXT)
        raise BuildFailed, "docker build failed for #{app}"
      end

      image_id = run("image", "inspect", "--format", IMAGE_ID_FORMAT, tag)&.strip
      raise BuildFailed, "docker image inspect found no image ID for #{app}" if image_id.nil? || image_id.empty?

      image_id
    end

    private

      def run(*args)
        @runner.call("docker", *args, chdir: @root)
      end

      # Build progress goes to the launcher's own stderr, so a developer sees
      # it; only standard output is captured.
      def run_docker(env, argv, chdir:)
        output, status = Open3.capture2(env, *argv, chdir:, unsetenv_others: true)
        status.success? ? output : nil
      rescue SystemCallError
        nil
      end
  end
end
