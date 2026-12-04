# frozen_string_literal: true

# Judges one AC4 restart (docs/architecture/timekeeping-soa.md section 13):
# "Rebuild and restart Timekeeping while the monolith stays at its prior
# artifact, then the monolith while Timekeeping stays unchanged; versions
# recorded". It compares snapshots only, so every way the proof can go red is
# checked without Docker.
#
# Container names are never compared: a replacement container reuses the
# fixed --name, so only IDs tell an old container from a new one.
module RestartVerdict
  IMAGE_ID_PREFIX = "sha256:"

  # id: the container's full ID. image: the image ID it runs.
  Container = Data.define(:id, :image)
  # One application as deployed: its launcher's pid, its long-running
  # containers in Procfile order, and its versions record (the record of
  # that application inside versions-<app>.json), or nil when none was read.
  Deployment = Data.define(:launcher, :containers, :version) do
    def container_ids = containers.map(&:id)

    def image = version.is_a?(Hash) ? version["image"] : nil
  end
  # restarted_version_rewritten: the restarted application's versions file
  # was written at or after the moment its restart began.
  Restart = Data.define(:app, :fixed_app, :fixed_before, :fixed_after, :restarted_before, :restarted_after,
                        :restarted_version_rewritten)

  module_function

  # Every rule the restart broke, as one message each; [] means it is proven.
  def failures(restart)
    fixed_failures(restart) + restarted_failures(restart)
  end

  # The fixed application must keep its launcher, its containers, its
  # recorded version and the image that version names. Empty lists and a
  # missing image fail first, so nothing compares equal by being absent.
  def fixed_failures(restart)
    fixed = restart.fixed_app
    before = restart.fixed_before
    after = restart.fixed_after
    during = "while #{restart.app} restarted"
    failures = []
    failures << "#{fixed}: no running container was found before #{restart.app} restarted" if before.containers.empty?
    failures << "#{fixed}: no image ID was recorded before #{restart.app} restarted" unless image_id?(before.image)
    failures << "#{fixed}: its launcher changed #{during}" unless after.launcher == before.launcher
    unless after.container_ids == before.container_ids
      failures << "#{fixed}: its container IDs changed #{during}: " \
                  "#{before.container_ids.inspect} became #{after.container_ids.inspect}"
    end
    if after.image != before.image
      failures << "#{fixed}: its recorded image changed #{during}: #{before.image.inspect} became #{after.image.inspect}"
    elsif after.version != before.version
      failures << "#{fixed}: its recorded version changed #{during}"
    end
    failures + image_mismatches(fixed, before) + image_mismatches(fixed, after)
  end

  # The restarted application must come back with only new containers and a
  # new launcher, and must have written a version naming the image its new
  # containers run. Its image ID may equal the one before: a rebuild of
  # unchanged source answers the same ID from the build cache.
  def restarted_failures(restart)
    app = restart.app
    before = restart.restarted_before
    after = restart.restarted_after
    failures = []
    failures << "#{app}: no running container was found after its restart" if after.containers.empty?
    kept = after.container_ids & before.container_ids
    failures << "#{app}: containers survived its restart: #{kept.inspect}" if kept.any?
    failures << "#{app}: its launcher survived its restart" if after.launcher == before.launcher
    failures << "#{app}: the restart recorded no new version" unless restart.restarted_version_rewritten
    failures << "#{app}: no image ID was recorded after its restart" unless image_id?(after.image)
    failures + image_mismatches(app, after)
  end

  # Containers that run an image other than the one their application
  # recorded, so the record would name an artifact that is not deployed.
  def image_mismatches(app, deployment)
    deployment.containers.reject { |container| container.image == deployment.image }.map do |container|
      "#{app}: container #{container.id} runs #{container.image.inspect}, " \
        "not the recorded image #{deployment.image.inspect}"
    end
  end

  def image_id?(value)
    value.is_a?(String) && value.start_with?(IMAGE_ID_PREFIX) && value.length > IMAGE_ID_PREFIX.length
  end
end
