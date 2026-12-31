# frozen_string_literal: true

require_relative "lib/tremula/version"

Gem::Specification.new do |spec|
  spec.name = "tremula"
  spec.version = Tremula::VERSION
  spec.authors = ["Stephen Belanger"]
  spec.summary = "Official Ruby client for Tremula"
  spec.description = "Multiplexed binary CBOR client and topology-aware cluster client for Tremula."
  spec.homepage = "https://github.com/Qard/tremula-ruby"
  spec.license = "MIT"
  spec.required_ruby_version = ">= 3.2.0"

  spec.metadata["source_code_uri"] = spec.homepage

  spec.files = Dir.glob("lib/**/*.rb") + %w[README.md LICENSE]
  spec.require_paths = ["lib"]
end
