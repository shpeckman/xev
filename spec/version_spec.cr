require "./spec_helper"
require "yaml"

describe "Xev::VERSION" do
  it "matches shard.yml" do
    shard = YAML.parse(File.read(File.join(__DIR__, "..", "shard.yml")))
    Xev::VERSION.should eq(shard["version"].as_s)
  end
end
