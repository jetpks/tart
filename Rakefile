# frozen_string_literal: true

require "rake/testtask"

# The vendored pi model catalogue (I71 R1): the offline, operator-run
# refresh — reads a LOCAL pi checkout only (ENV["PI_REPO"], default `../pi`
# beside the tart root), copies the committed data files VERBATIM and
# regenerates tart's own .manifest.json (per-file sha256, the clone's HEAD
# sha as the revision — content-hash discipline borrowed from pi's
# update-model-catalog-pin.mjs, never its network). NEVER fetches: no HTTP
# client of any kind is reachable from this file — the only sanctioned
# updater is this task, and it is offline by law.
#
# The data dir is GENERATED in a pi checkout (pi builds hydrate
# packages/ai/src/providers/data from the published pi.dev catalogue; the
# files were never committed in-tree), so PI_REPO must point at a checkout
# whose data dir exists — see vendor/pi-models/ATTRIBUTION.md for the
# hydration recipe. An optional PI_CATALOG_REVISION records WHICH published
# catalogue revision produced those bytes (the pi checkout sha alone does
# not determine them); leaving it unset keeps the historical manifest
# shape byte-for-byte.
desc "Refresh vendor/pi-models from a hydrated local pi clone (operator-run, offline; PI_REPO=<path>, default ../pi)"
task "models:vendor:refresh" do
  require "json"
  require "digest"
  require "fileutils"
  require "shellwords"

  repo = ENV["PI_REPO"] || File.expand_path("../pi", __dir__)
  data = File.join(repo, "packages/ai/src/providers/data")
  unless File.directory?(data)
    abort "models:vendor:refresh: pi checkout not found at #{repo} " \
      "(expected #{data}); point PI_REPO at a local clone of the pi repo " \
      "(the data dir is generated — hydrate it first, see " \
      "vendor/pi-models/ATTRIBUTION.md)"
  end

  out = "vendor/pi-models"
  # The non-hidden *.json set only: pi's own .manifest.json (a dotfile) is
  # NOT copied — tart records its OWN manifest over the copied files.
  files = Dir[File.join(data, "*.json")].map { |path| File.basename(path) }.sort
  if files.empty?
    abort "models:vendor:refresh: no provider data files in #{data} — pi does not " \
      "commit them; hydrate the checkout from the published catalogue first " \
      "(see vendor/pi-models/ATTRIBUTION.md)"
  end

  FileUtils.mkdir_p(out)
  files.each do |name|
    FileUtils.cp(File.join(data, name), File.join(out, name))
  end

  revision = %x(git -C #{Shellwords.escape(repo)} rev-parse HEAD 2>/dev/null).strip
  manifest = {
    "source" => "pi (https://github.com/earendil-works/pi) packages/ai/src/providers/data",
    "revision" => revision,
    "generatedAt" => Time.now.utc.strftime("%Y-%m-%dT%H:%M:%SZ")
  }
  catalog_revision = ENV["PI_CATALOG_REVISION"].to_s.strip
  manifest["catalogRevision"] = catalog_revision unless catalog_revision.empty?
  manifest["files"] = files.to_h do |name|
    [name, Digest::SHA256.hexdigest(File.binread(File.join(out, name)))]
  end
  File.write(File.join(out, ".manifest.json"), JSON.pretty_generate(manifest) + "\n")
  puts "models:vendor:refresh: copied #{files.size} data files from #{repo} " \
    "(revision #{revision.empty? ? "unknown" : revision})" \
    "#{catalog_revision.empty? ? "" : " (catalog #{catalog_revision})"}"
end


# I84: the parallel test path (arch Law 2) — ADDITIVE ONLY. `rake test` and
# its :test task below stay byte-stable and REMAIN the canonical gate; this
# task shells to the stdlib-only runner (test/support/parallel_runner.rb),
# whose verdict must match the serial one. Jobs: TART_TEST_JOBS, default 8.
desc "Run the full suite across parallel minitest workers (TART_TEST_JOBS env, default 8; rake test stays the canonical gate)"
task "test:par" do
  ruby "test/support/parallel_runner.rb"
end


Rake::TestTask.new(:test) do |t|
  t.libs << "test"
  t.libs << "lib"
  t.test_files = FileList["test/**/*_test.rb", "gems/tui-split-rig/test/**/*_test.rb"]
  t.warning = false
end

task default: :test
