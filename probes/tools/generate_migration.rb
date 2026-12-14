# road generate migration, on CRuby (the developer command never goes into an app): the
# first migration of an empty index, numbering, refusals and their recovery hints, and
# that a refusal or a dry run changes no file. Paths have spaces; <tmp> is the scratch dir.
require "open3"
require "tmpdir"
require "fileutils"
require "rbconfig"
require "digest"

ROAD = File.expand_path("../../bin/road", __dir__)

def snapshot(app)
  Dir.glob("**/*", File::FNM_DOTMATCH, base: app).sort.reject { |f| f.end_with?(".") }.map do |f|
    path = File.join(app, f)
    File.directory?(path) ? "#{f}/" : "#{f}:#{Digest::SHA256.file(path).hexdigest[0, 8]}"
  end
end

def gen(app, label, *args)
  before = snapshot(app)
  out, err, status = Open3.capture3(RbConfig.ruby, ROAD, "generate", "migration", *args, chdir: app)
  changed = snapshot(app) != before
  puts "#{label}: exit #{status.exitstatus}#{changed ? ", files changed" : ", nothing changed"}"
  (out + err).gsub($tmp, "<tmp>").each_line { |line| puts "  #{line.rstrip}" }
end

def fresh(name, index: "")
  app = File.join($tmp, name)
  FileUtils.mkdir_p(File.join(app, "db"))
  File.write(File.join(app, "db/migrations.rb"), index) unless index.nil?
  app
end

Dir.mktmpdir do |base|
  $tmp = File.realpath(base)
  app = fresh("my app")
  gen app, "empty index, no directory, dry run", "create_events", "--dry-run"
  gen app, "empty index, no directory", "create_events"
  puts File.read(File.join(app, "db/migrations/001_create_events.rb")).lines.drop(3).join
  gen app, "second", "add_venue_to_events"
  puts File.read(File.join(app, "db/migrations/002_add_venue_to_events.rb")).lines.drop(3).join
  gen app, "a neutral name", "backfill_slugs"
  puts File.read(File.join(app, "db/migrations/003_backfill_slugs.rb")).lines.drop(4).first
  puts "index:"
  File.read(File.join(app, "db/migrations.rb")).each_line { |line| puts "  #{line}" }
  gen app, "an existing name", "create_events"
  gen app, "an invalid name", "Create-Events"
  gen app, "no name", "--dry-run"

  existing = fresh("comments only", index: "# Each migration is one require_relative line.\n")
  FileUtils.mkdir_p(File.join(existing, "db/migrations"))
  gen existing, "an index of comments and an empty directory", "create_tags"

  gen fresh("no index", index: nil), "no index", "create_events"
  dangling = fresh("dangling", index: "require_relative \"migrations/001_create_events\"\n")
  gen dangling, "an index requiring files, no directory", "add_x"
  FileUtils.mkdir_p(File.join(dangling, "db/migrations"))
  gen dangling, "an index requiring a missing file", "add_x"
  other = fresh("other requires", index: "require_relative \"../lib/helpers\"\n")
  gen other, "an index requiring something else", "add_x"
  file = fresh("dir is a file")
  File.write(File.join(file, "db/migrations"), "")
  gen file, "db/migrations is a file", "add_x"
  stray = fresh("stray")
  FileUtils.mkdir_p(File.join(stray, "db/migrations"))
  File.write(File.join(stray, "db/migrations/notes.txt"), "")
  gen stray, "a stray file", "add_x"
  twice = fresh("two versions", index: "require_relative \"migrations/001_a\"\nrequire_relative \"migrations/001_b\"\n")
  FileUtils.mkdir_p(File.join(twice, "db/migrations"))
  %w[001_a 001_b].each { |f| File.write(File.join(twice, "db/migrations/#{f}.rb"), "") }
  gen twice, "a version used twice", "add_x"
  unlisted = fresh("unlisted", index: "")
  FileUtils.mkdir_p(File.join(unlisted, "db/migrations"))
  File.write(File.join(unlisted, "db/migrations/001_a.rb"), "")
  gen unlisted, "a file the index does not require", "add_x"

  wide = fresh("wide", index: %(require_relative "migrations/999_last"\n))
  FileUtils.mkdir_p(File.join(wide, "db/migrations"))
  File.write(File.join(wide, "db/migrations/999_last.rb"), "")
  gen wide, "cross 999", "next_version"
  gen wide, "after 1000", "more_changes"
  gen fresh("invalid", index: "broken index\n"), "invalid index", "add_x"

  locked = fresh("read only")
  File.chmod(0o555, File.join(locked, "db"))
  gen locked, "db/ not writable", "create_events"
  File.chmod(0o755, File.join(locked, "db"))
end
