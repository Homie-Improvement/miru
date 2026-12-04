# frozen_string_literal: true

require "rails_helper"

RSpec.describe RestartVerdict do
  context "more tests 10" do
    it "fails when the fixed application's recorded image ID changes across the other's restart" do
      container = ->(id, image) { RestartVerdict::Container.new(id:, image:) }
      record = ->(image) { { "revision" => "a" * 40, "tree" => "b" * 40, "dirty" => false, "image" => image } }
      deployment = lambda do |launcher, ids, image|
        RestartVerdict::Deployment.new(launcher:, containers: ids.map { |id| container.call(id, image) }, version: record.call(image))
      end

      # "The proof fails if any of the other application's container IDs changes or its recorded image ID changes."
      # The fixed monolith keeps its container IDs, but its recorded image (and the image its containers run) changed.
      restart = RestartVerdict::Restart.new(
        app: :timekeeping, fixed_app: :monolith,
        fixed_before: deployment.call("101", %w[mono-web mono-relay mono-ops], "sha256:monolith-before"),
        fixed_after: deployment.call("101", %w[mono-web mono-relay mono-ops], "sha256:monolith-after"),
        restarted_before: deployment.call("201", %w[tk-web-old tk-relay-old], "sha256:timekeeping"),
        restarted_after: deployment.call("202", %w[tk-web-new tk-relay-new], "sha256:timekeeping"),
        restarted_version_rewritten: true
      )

      failures = RestartVerdict.failures(restart)

      expect(failures).not_to be_empty
      expect(failures.join("\n")).to match(/monolith/)
      expect(failures.join("\n")).to match(/image/)
    end
  end

  context "more tests 11" do
    it "fails when the fixed application's versions record has no image on either side, never counting nil as unchanged" do
      unrecorded = { "revision" => "a" * 40, "tree" => "b" * 40, "dirty" => false }
      fixed = lambda do
        RestartVerdict::Deployment.new(
          launcher: "101",
          containers: [RestartVerdict::Container.new(id: "mono-web", image: "sha256:monolith")],
          version: unrecorded
        )
      end
      restarted = lambda do |launcher, id|
        RestartVerdict::Deployment.new(
          launcher:,
          containers: [RestartVerdict::Container.new(id:, image: "sha256:timekeeping")],
          version: { "revision" => "c" * 40, "image" => "sha256:timekeeping" }
        )
      end

      # "The proof fails if any of the other application's container IDs changes or its recorded image ID changes."
      # A record without an image cannot show that the image stayed the same, so equal records must not pass.
      restart = RestartVerdict::Restart.new(
        app: :timekeeping, fixed_app: :monolith,
        fixed_before: fixed.call, fixed_after: fixed.call,
        restarted_before: restarted.call("201", "tk-web-old"),
        restarted_after: restarted.call("202", "tk-web-new"),
        restarted_version_rewritten: true
      )

      failures = RestartVerdict.failures(restart)

      expect(failures).not_to be_empty
      expect(failures.join("\n")).to match(/monolith/)
    end
  end

  context "more tests 12" do
    it "accepts a cached same-source rebuild whose image ID is unchanged when its containers are new and its version was rewritten" do
      deployment = lambda do |launcher, ids, image|
        RestartVerdict::Deployment.new(
          launcher:,
          containers: ids.map { |id| RestartVerdict::Container.new(id:, image:) },
          version: { "revision" => "a" * 40, "tree" => "b" * 40, "dirty" => false, "image" => image }
        )
      end

      # "Check that the restarted application has new container IDs and a newly recorded version."
      # A rebuild of unchanged source answers the same image ID from the build cache, so an equal image ID is not a failure.
      restart = RestartVerdict::Restart.new(
        app: :monolith, fixed_app: :timekeeping,
        fixed_before: deployment.call("201", %w[tk-web tk-relay], "sha256:timekeeping"),
        fixed_after: deployment.call("201", %w[tk-web tk-relay], "sha256:timekeeping"),
        restarted_before: deployment.call("101", %w[mono-web-old mono-relay-old mono-ops-old], "sha256:monolith"),
        restarted_after: deployment.call("102", %w[mono-web-new mono-relay-new mono-ops-new], "sha256:monolith"),
        restarted_version_rewritten: true
      )

      expect(RestartVerdict.failures(restart)).to eq([])
    end
  end

  context "more tests 13" do
    it "fails when the restarted application's versions file was not rewritten during its restart" do
      deployment = lambda do |launcher, ids, image|
        RestartVerdict::Deployment.new(
          launcher:,
          containers: ids.map { |id| RestartVerdict::Container.new(id:, image:) },
          version: { "revision" => "a" * 40, "image" => image }
        )
      end

      # "Check that the restarted application has new container IDs and a newly recorded version."
      restart = RestartVerdict::Restart.new(
        app: :timekeeping, fixed_app: :monolith,
        fixed_before: deployment.call("101", %w[mono-web mono-relay mono-ops], "sha256:monolith"),
        fixed_after: deployment.call("101", %w[mono-web mono-relay mono-ops], "sha256:monolith"),
        restarted_before: deployment.call("201", %w[tk-web-old tk-relay-old], "sha256:timekeeping"),
        restarted_after: deployment.call("202", %w[tk-web-new tk-relay-new], "sha256:timekeeping"),
        restarted_version_rewritten: false
      )

      failures = RestartVerdict.failures(restart)

      expect(failures).not_to be_empty
      expect(failures.join("\n")).to match(/timekeeping/)
    end
  end

  context "more tests 14" do
    # "Check that the restarted application has new container IDs and a newly recorded version."
    # A rebuild of unchanged source answers the same image ID from the build cache, so the
    # restarted application's image ID may stay equal; only its containers must be new.
    it "lists no failure for a valid restart whose cached rebuild kept the same image ID" do
      container = ->(id, image) { RestartVerdict::Container.new(id:, image:) }
      fixed_version = { "revision" => "a" * 40, "image" => "sha256:#{'1' * 64}" }
      restarted_version = { "revision" => "b" * 40, "image" => "sha256:#{'2' * 64}" }
      fixed = RestartVerdict::Deployment.new(
        launcher: "100",
        containers: [container.call("fixed-web", fixed_version["image"]), container.call("fixed-relay", fixed_version["image"])],
        version: fixed_version
      )
      restart = RestartVerdict::Restart.new(
        app: :timekeeping, fixed_app: :monolith, fixed_before: fixed, fixed_after: fixed,
        restarted_before: RestartVerdict::Deployment.new(launcher: "200",
                                                         containers: [container.call("old-web", restarted_version["image"])],
                                                         version: restarted_version),
        restarted_after: RestartVerdict::Deployment.new(launcher: "300",
                                                        containers: [container.call("new-web", restarted_version["image"])],
                                                        version: restarted_version),
        restarted_version_rewritten: true
      )

      expect(described_class.failures(restart)).to eq([])
    end
  end

  context "more tests 15" do
    # "The proof fails if any of the other application's container IDs changes or its recorded image ID changes."
    it "fails when one of the fixed application's container IDs changes across the other's restart" do
      container = ->(id, image) { RestartVerdict::Container.new(id:, image:) }
      fixed_version = { "revision" => "a" * 40, "image" => "sha256:#{'1' * 64}" }
      restarted_version = { "revision" => "b" * 40, "image" => "sha256:#{'2' * 64}" }
      fixed_before = RestartVerdict::Deployment.new(
        launcher: "100",
        containers: [container.call("fixed-web", fixed_version["image"]), container.call("fixed-relay", fixed_version["image"])],
        version: fixed_version
      )
      fixed_after = RestartVerdict::Deployment.new(
        launcher: "100",
        containers: [container.call("fixed-web", fixed_version["image"]), container.call("replaced-relay", fixed_version["image"])],
        version: fixed_version
      )
      restart = RestartVerdict::Restart.new(
        app: :timekeeping, fixed_app: :monolith, fixed_before:, fixed_after:,
        restarted_before: RestartVerdict::Deployment.new(launcher: "200",
                                                         containers: [container.call("old-web", restarted_version["image"])],
                                                         version: restarted_version),
        restarted_after: RestartVerdict::Deployment.new(launcher: "300",
                                                        containers: [container.call("new-web", restarted_version["image"])],
                                                        version: restarted_version),
        restarted_version_rewritten: true
      )

      failures = described_class.failures(restart)

      expect(failures).not_to be_empty
      expect(failures.join("\n")).to include("monolith")
    end
  end

  context "more tests 16" do
    # "The proof fails if any of the other application's container IDs changes or its recorded image ID changes."
    it "fails when the fixed application's recorded image ID changes across the other's restart" do
      container = ->(id, image) { RestartVerdict::Container.new(id:, image:) }
      old_image = "sha256:#{'1' * 64}"
      new_image = "sha256:#{'3' * 64}"
      restarted_version = { "revision" => "b" * 40, "image" => "sha256:#{'2' * 64}" }
      fixed_before = RestartVerdict::Deployment.new(
        launcher: "100", containers: [container.call("fixed-web", old_image)],
        version: { "revision" => "a" * 40, "image" => old_image }
      )
      # The containers are untouched; only the recorded image moved.
      fixed_after = RestartVerdict::Deployment.new(
        launcher: "100", containers: [container.call("fixed-web", old_image)],
        version: { "revision" => "a" * 40, "image" => new_image }
      )
      restart = RestartVerdict::Restart.new(
        app: :timekeeping, fixed_app: :monolith, fixed_before:, fixed_after:,
        restarted_before: RestartVerdict::Deployment.new(launcher: "200",
                                                         containers: [container.call("old-web", restarted_version["image"])],
                                                         version: restarted_version),
        restarted_after: RestartVerdict::Deployment.new(launcher: "300",
                                                        containers: [container.call("new-web", restarted_version["image"])],
                                                        version: restarted_version),
        restarted_version_rewritten: true
      )

      failures = described_class.failures(restart)

      expect(failures).not_to be_empty
      expect(failures.join("\n")).to include("monolith")
    end
  end

  context "more tests 17" do
    # "The proof fails if any of the other application's container IDs changes or its recorded image ID changes."
    # An unchanged nothing (no image field, no containers) must not count as an unchanged deployment.
    it "fails rather than passing when the fixed application recorded no image and listed no containers on either side" do
      container = ->(id, image) { RestartVerdict::Container.new(id:, image:) }
      restarted_version = { "revision" => "b" * 40, "image" => "sha256:#{'2' * 64}" }
      empty_fixed = RestartVerdict::Deployment.new(launcher: "100", containers: [], version: { "revision" => "a" * 40 })
      restart = RestartVerdict::Restart.new(
        app: :timekeeping, fixed_app: :monolith, fixed_before: empty_fixed, fixed_after: empty_fixed,
        restarted_before: RestartVerdict::Deployment.new(launcher: "200",
                                                         containers: [container.call("old-web", restarted_version["image"])],
                                                         version: restarted_version),
        restarted_after: RestartVerdict::Deployment.new(launcher: "300",
                                                        containers: [container.call("new-web", restarted_version["image"])],
                                                        version: restarted_version),
        restarted_version_rewritten: true
      )

      expect(described_class.failures(restart)).not_to be_empty
    end
  end

  context "more tests 18" do
    # "The proof fails if the restarted application keeps an old container ID."
    it "fails when the restarted application keeps one of its old container IDs" do
      container = ->(id, image) { RestartVerdict::Container.new(id:, image:) }
      fixed_version = { "revision" => "a" * 40, "image" => "sha256:#{'1' * 64}" }
      restarted_version = { "revision" => "b" * 40, "image" => "sha256:#{'2' * 64}" }
      fixed = RestartVerdict::Deployment.new(launcher: "100", containers: [container.call("fixed-web", fixed_version["image"])],
                                             version: fixed_version)
      restart = RestartVerdict::Restart.new(
        app: :timekeeping, fixed_app: :monolith, fixed_before: fixed, fixed_after: fixed,
        restarted_before: RestartVerdict::Deployment.new(
          launcher: "200",
          containers: [container.call("old-web", restarted_version["image"]), container.call("old-relay", restarted_version["image"])],
          version: restarted_version
        ),
        restarted_after: RestartVerdict::Deployment.new(
          launcher: "300",
          containers: [container.call("new-web", restarted_version["image"]), container.call("old-relay", restarted_version["image"])],
          version: restarted_version
        ),
        restarted_version_rewritten: true
      )

      failures = described_class.failures(restart)

      expect(failures).not_to be_empty
      expect(failures.join("\n")).to include("timekeeping")
    end
  end

  context "more tests 19" do
    # "Check that the restarted application has new container IDs and a newly recorded version."
    # An empty list after the restart shares no ID with the old one, but proves no restart.
    it "fails when the restarted application came back with no containers at all" do
      container = ->(id, image) { RestartVerdict::Container.new(id:, image:) }
      fixed_version = { "revision" => "a" * 40, "image" => "sha256:#{'1' * 64}" }
      restarted_version = { "revision" => "b" * 40, "image" => "sha256:#{'2' * 64}" }
      fixed = RestartVerdict::Deployment.new(launcher: "100", containers: [container.call("fixed-web", fixed_version["image"])],
                                             version: fixed_version)
      restart = RestartVerdict::Restart.new(
        app: :timekeeping, fixed_app: :monolith, fixed_before: fixed, fixed_after: fixed,
        restarted_before: RestartVerdict::Deployment.new(launcher: "200",
                                                         containers: [container.call("old-web", restarted_version["image"])],
                                                         version: restarted_version),
        restarted_after: RestartVerdict::Deployment.new(launcher: "300", containers: [], version: restarted_version),
        restarted_version_rewritten: true
      )

      expect(described_class.failures(restart)).not_to be_empty
    end
  end

  context "more tests 20" do
    # "Check that the restarted application has new container IDs and a newly recorded version."
    it "fails when the restart recorded no new version for the restarted application" do
      container = ->(id, image) { RestartVerdict::Container.new(id:, image:) }
      fixed_version = { "revision" => "a" * 40, "image" => "sha256:#{'1' * 64}" }
      restarted_version = { "revision" => "b" * 40, "image" => "sha256:#{'2' * 64}" }
      fixed = RestartVerdict::Deployment.new(launcher: "100", containers: [container.call("fixed-web", fixed_version["image"])],
                                             version: fixed_version)
      restart = RestartVerdict::Restart.new(
        app: :timekeeping, fixed_app: :monolith, fixed_before: fixed, fixed_after: fixed,
        restarted_before: RestartVerdict::Deployment.new(launcher: "200",
                                                         containers: [container.call("old-web", restarted_version["image"])],
                                                         version: restarted_version),
        restarted_after: RestartVerdict::Deployment.new(launcher: "300",
                                                        containers: [container.call("new-web", restarted_version["image"])],
                                                        version: restarted_version),
        restarted_version_rewritten: false
      )

      expect(described_class.failures(restart)).not_to be_empty
    end
  end

  context "more tests 21" do
    # "The proof fails if any of the other application's container IDs changes or its recorded image ID changes."
    # Empty container lists and a missing image compare equal before and after; that must never count as unchanged.
    it "R2: a fixed side with no containers and no recorded image fails instead of comparing equal" do
      image = "sha256:#{'a' * 64}"
      old_tk = [RestartVerdict::Container.new(id: "tk-old-web", image:)]
      new_tk = [RestartVerdict::Container.new(id: "tk-new-web", image:)]
      tk_version = { "timekeeping" => { "revision" => "r", "image" => image } }
      empty_fixed = RestartVerdict::Deployment.new(launcher: "100", containers: [], version: { "monolith" => { "revision" => "r" } })
      restart = RestartVerdict::Restart.new(
        app: :timekeeping, fixed_app: :monolith,
        fixed_before: empty_fixed, fixed_after: empty_fixed,
        restarted_before: RestartVerdict::Deployment.new(launcher: "200", containers: old_tk, version: tk_version),
        restarted_after: RestartVerdict::Deployment.new(launcher: "300", containers: new_tk, version: tk_version),
        restarted_version_rewritten: true
      )

      failures = RestartVerdict.failures(restart)

      expect(failures).not_to be_empty
      expect(failures.join("\n")).to include("monolith")
    end
  end

  context "more tests 22" do
    # "The proof fails if the restarted application keeps an old container ID."
    it "R3: a restarted application that keeps one old container ID beside new ones fails" do
      mono_image = "sha256:#{'b' * 64}"
      tk_image = "sha256:#{'c' * 64}"
      mono = RestartVerdict::Deployment.new(
        launcher: "100",
        containers: [RestartVerdict::Container.new(id: "mono-web", image: mono_image)],
        version: { "monolith" => { "revision" => "r", "image" => mono_image } }
      )
      tk_version = { "timekeeping" => { "revision" => "r", "image" => tk_image } }
      before = RestartVerdict::Deployment.new(
        launcher: "200",
        containers: [RestartVerdict::Container.new(id: "tk-old-web", image: tk_image),
                     RestartVerdict::Container.new(id: "tk-old-relay", image: tk_image)],
        version: tk_version
      )
      after = RestartVerdict::Deployment.new(
        launcher: "300",
        containers: [RestartVerdict::Container.new(id: "tk-new-web", image: tk_image),
                     RestartVerdict::Container.new(id: "tk-old-relay", image: tk_image)],
        version: tk_version
      )
      restart = RestartVerdict::Restart.new(app: :timekeeping, fixed_app: :monolith, fixed_before: mono, fixed_after: mono,
                                            restarted_before: before, restarted_after: after,
                                            restarted_version_rewritten: true)

      failures = RestartVerdict.failures(restart)

      expect(failures).not_to be_empty
      expect(failures.join("\n")).to include("timekeeping")
    end
  end

  context "more tests 23" do
    # "The proof fails if the restarted application keeps an old container ID."
    # An empty list after the restart shares no ID with the list before, but nothing came back up.
    it "R3: a restarted application with no containers after the restart fails rather than counting as all new" do
      mono_image = "sha256:#{'b' * 64}"
      tk_image = "sha256:#{'c' * 64}"
      mono = RestartVerdict::Deployment.new(
        launcher: "100",
        containers: [RestartVerdict::Container.new(id: "mono-web", image: mono_image)],
        version: { "monolith" => { "revision" => "r", "image" => mono_image } }
      )
      tk_version = { "timekeeping" => { "revision" => "r", "image" => tk_image } }
      before = RestartVerdict::Deployment.new(
        launcher: "200", containers: [RestartVerdict::Container.new(id: "tk-old-web", image: tk_image)], version: tk_version
      )
      after = RestartVerdict::Deployment.new(launcher: "300", containers: [], version: tk_version)
      restart = RestartVerdict::Restart.new(app: :timekeeping, fixed_app: :monolith, fixed_before: mono, fixed_after: mono,
                                            restarted_before: before, restarted_after: after,
                                            restarted_version_rewritten: true)

      expect(RestartVerdict.failures(restart)).not_to be_empty
    end
  end

  context "more tests 24" do
    # "The proof fails if any of the other application's container IDs changes or its recorded image ID changes."
    it "R2: the fixed application's recorded image ID changing while its container IDs stay the same fails" do
      old_image = "sha256:#{'1' * 64}"
      new_image = "sha256:#{'2' * 64}"
      tk_image = "sha256:#{'c' * 64}"
      mono_containers = [RestartVerdict::Container.new(id: "mono-web", image: old_image)]
      mono_before = RestartVerdict::Deployment.new(
        launcher: "100", containers: mono_containers, version: { "monolith" => { "revision" => "r", "image" => old_image } }
      )
      mono_after = RestartVerdict::Deployment.new(
        launcher: "100", containers: mono_containers, version: { "monolith" => { "revision" => "r", "image" => new_image } }
      )
      tk_version = { "timekeeping" => { "revision" => "r", "image" => tk_image } }
      restart = RestartVerdict::Restart.new(
        app: :timekeeping, fixed_app: :monolith, fixed_before: mono_before, fixed_after: mono_after,
        restarted_before: RestartVerdict::Deployment.new(
          launcher: "200", containers: [RestartVerdict::Container.new(id: "tk-old", image: tk_image)], version: tk_version
        ),
        restarted_after: RestartVerdict::Deployment.new(
          launcher: "300", containers: [RestartVerdict::Container.new(id: "tk-new", image: tk_image)], version: tk_version
        ),
        restarted_version_rewritten: true
      )

      failures = RestartVerdict.failures(restart)

      expect(failures).not_to be_empty
      expect(failures.join("\n")).to include("monolith")
    end
  end

  context "more tests 25" do
    # "Check that the restarted application has new container IDs and a newly recorded version."
    # A stale versions file left from before the restart must not pass as a newly recorded version.
    it "R4: a restarted application whose versions file was not rewritten during the restart fails" do
      mono_image = "sha256:#{'b' * 64}"
      tk_image = "sha256:#{'c' * 64}"
      mono = RestartVerdict::Deployment.new(
        launcher: "100",
        containers: [RestartVerdict::Container.new(id: "mono-web", image: mono_image)],
        version: { "monolith" => { "revision" => "r", "image" => mono_image } }
      )
      tk_version = { "timekeeping" => { "revision" => "r", "image" => tk_image } }
      restart = RestartVerdict::Restart.new(
        app: :timekeeping, fixed_app: :monolith, fixed_before: mono, fixed_after: mono,
        restarted_before: RestartVerdict::Deployment.new(
          launcher: "200", containers: [RestartVerdict::Container.new(id: "tk-old", image: tk_image)], version: tk_version
        ),
        restarted_after: RestartVerdict::Deployment.new(
          launcher: "300", containers: [RestartVerdict::Container.new(id: "tk-new", image: tk_image)], version: tk_version
        ),
        restarted_version_rewritten: false
      )

      expect(RestartVerdict.failures(restart)).not_to be_empty
    end
  end
end
