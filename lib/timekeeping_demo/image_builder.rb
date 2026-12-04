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
    IMAGES = {
      monolith: { tag: "miru-monolith:demo", dockerfile: "Dockerfile" },
      timekeeping: { tag: "miru-timekeeping:demo", dockerfile: "timekeeping/Dockerfile" }
    }.freeze
    BUILD_CONTEXT = "."
    IMAGE_ID_FORMAT = "{{.Id}}"

    # runner: called with a docker argv and chdir:, answers the command's
    # standard output, or nil when the command failed. The default runs docker
    # through Open3.
    def initialize(root:, runner: method(:run_docker).to_proc)
      @root = root
      @runner = runner
    end

    # Answers the image ID, such as "sha256:...". Raises BuildFailed when the
    # build or the inspect fails. The messages name the application only: the
    # build output is not repeated, so nothing it prints reaches the caller's
    # logs a second time.
    def build(app)
      image = IMAGES.fetch(app)
      tag = image.fetch(:tag)
      raise BuildFailed, "docker build failed for #{app}" unless run("build", "-f", image.fetch(:dockerfile), "-t", tag, BUILD_CONTEXT)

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
      def run_docker(*argv, chdir:)
        output, status = Open3.capture2(*argv, chdir:)
        status.success? ? output : nil
      rescue SystemCallError
        nil
      end
  end
end
