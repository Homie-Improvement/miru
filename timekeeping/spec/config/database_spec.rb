# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Timekeeping database configuration" do
  # The relay worker and dispatcher are processes the Solid Queue supervisor
  # forks. On Apple Silicon Macs, a forked process whose connection negotiates
  # GSS encryption crashes with SIGSEGV, so the relay never runs (the monolith
  # hit the same crash, #2059).
  it "turns GSS encryption off in every environment" do
    rendered = ERB.new(Rails.root.join("config/database.yml").read).result
    config = YAML.safe_load(rendered, aliases: true)

    %w[development test production].each do |environment|
      expect(config.fetch(environment).fetch("timekeeping")["gssencmode"]).to eq("disable"), environment
    end
  end

  it "opens its connection with GSS encryption off, even though the URL names the database" do
    expect(ApplicationRecord.connection.raw_connection.conninfo_hash[:gssencmode]).to eq("disable")
  end
end
