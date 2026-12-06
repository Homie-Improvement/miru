# frozen_string_literal: true

# Puma settings for the monolith process that serves only Timekeeping's
# reference read (config/timekeeping_reference.ru). The bind address comes
# from the command line.
#
# One process, no workers: its threads exist only so the reference read
# never waits for a main web thread. config/database.yml sizes this
# process's connection pool from the same RAILS_MAX_THREADS, so every thread
# can hold a connection. Like config/puma_timekeeping_demo.rb, it leaves out
# config/puma.rb's Solid Queue plugin.

max_threads = ENV.fetch("RAILS_MAX_THREADS", 3).to_i
threads max_threads, max_threads

environment ENV.fetch("RAILS_ENV", "development")

# A pid file of its own, so neither the main web server nor the demo's web
# process blocks this one.
pidfile "tmp/pids/timekeeping-demo-monolith-reference.pid"
