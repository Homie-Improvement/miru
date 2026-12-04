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

  context "more tests 21" do
    # "The proof fails if any of the other application's container IDs changes or its recorded image ID changes."
    # Empty container lists and a missing image compare equal before and after; that must never count as unchanged.
    it "R2: a fixed side with no containers and no recorded image fails instead of comparing equal" do
      image = "sha256:#{'a' * 64}"
      old_tk = [RestartVerdict::Container.new(id: "tk-old-web", image:)]
      new_tk = [RestartVerdict::Container.new(id: "tk-new-web", image:)]
      tk_version = { "revision" => "r", "image" => image }
      empty_fixed = RestartVerdict::Deployment.new(launcher: "100", containers: [], version: { "revision" => "r" })
      restart = RestartVerdict::Restart.new(
        app: :timekeeping, fixed_app: :monolith,
        fixed_before: empty_fixed, fixed_after: empty_fixed,
        restarted_before: RestartVerdict::Deployment.new(launcher: "200", containers: old_tk, version: tk_version),
        restarted_after: RestartVerdict::Deployment.new(launcher: "300", containers: new_tk, version: tk_version),
        restarted_version_rewritten: true
      )

      failures = RestartVerdict.failures(restart)

      expect(failures).not_to be_empty
      expect(failures).to all(start_with("monolith:"))
    end
  end

  # Each example below breaks exactly one rule of an otherwise valid restart,
  # so its failure cannot be produced by a different rule.
  context "one broken rule at a time" do
    let(:single_rule_mono_image) { "sha256:#{'m' * 64}" }
    let(:single_rule_tk_image) { "sha256:#{'t' * 64}" }

    def single_rule_deployment(launcher, ids, recorded_image, running_image = recorded_image)
      RestartVerdict::Deployment.new(
        launcher:,
        containers: ids.map { |id| RestartVerdict::Container.new(id:, image: running_image) },
        version: { "revision" => "r", "image" => recorded_image }
      )
    end

    def single_rule_restart(fixed_before: nil, fixed_after: nil, restarted_after: nil)
      fixed = single_rule_deployment("100", %w[mono-web], single_rule_mono_image)
      RestartVerdict::Restart.new(
        app: :timekeeping, fixed_app: :monolith,
        fixed_before: fixed_before || fixed, fixed_after: fixed_after || fixed,
        restarted_before: single_rule_deployment("200", %w[tk-web-old], single_rule_tk_image),
        restarted_after: restarted_after || single_rule_deployment("300", %w[tk-web-new], single_rule_tk_image),
        restarted_version_rewritten: true
      )
    end

    it "accepts the valid baseline restart" do
      expect(described_class.failures(single_rule_restart)).to eq([])
    end

    it "fails only on the empty container list when the fixed side has no containers" do
      empty = single_rule_deployment("100", [], single_rule_mono_image)

      expect(described_class.failures(single_rule_restart(fixed_before: empty, fixed_after: empty)))
        .to eq(["monolith: no running container was found before timekeeping restarted"])
    end

    it "fails only on the image mismatch when a fixed container runs an image other than the recorded one" do
      other = "sha256:#{'x' * 64}"
      mismatched = single_rule_deployment("100", %w[mono-web], single_rule_mono_image, other)

      expect(described_class.failures(single_rule_restart(fixed_before: mismatched, fixed_after: mismatched)))
        .to eq(Array.new(2, "monolith: container mono-web runs #{other.inspect}, " \
                            "not the recorded image #{single_rule_mono_image.inspect}"))
    end

    it "fails only on the image mismatch when a restarted container runs an image other than the recorded one" do
      other = "sha256:#{'x' * 64}"
      mismatched = single_rule_deployment("300", %w[tk-web-new], single_rule_tk_image, other)

      expect(described_class.failures(single_rule_restart(restarted_after: mismatched)))
        .to eq(["timekeeping: container tk-web-new runs #{other.inspect}, " \
                "not the recorded image #{single_rule_tk_image.inspect}"])
    end
  end
end
