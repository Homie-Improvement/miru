# frozen_string_literal: true

module TimekeepingDemo
  # One container of the demo runtime: the application it belongs to, the
  # container's name, the `docker run` arguments that start it, and the whole
  # environment the docker client is spawned with. That environment holds the
  # value of every key the arguments forward with a bare `-e KEY`, plus the
  # keys the docker client itself needs, which are never forwarded.
  ProcessSpec = Data.define(:name, :app, :container, :argv, :env)
end
