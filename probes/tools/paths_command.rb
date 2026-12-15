# CRuby-only probe for `road paths` (Road::PathsCommand): generation, --check current/stale/missing,
# --module, --app, and argument validation.
require "stringio"
require "tmpdir"
require_relative "../../lib/road/paths_command"

def run_cmd(argv)
  out = StringIO.new
  err = StringIO.new
  code = Road::PathsCommand.run(argv, "road paths", out, err)
  [code, out.string, err.string]
end

Dir.mktmpdir do |dir|
  app_file = File.join(dir, "app.rb")
  out_file = File.join(dir, "paths.rb")
  File.write(app_file, <<~RUBY)
    require_relative "#{File.expand_path("../../lib/road", __dir__)}"
    class PathsCliProbeApp < Road
      get "/items", as: :items do text "items" end
      get "/items/:id(int)", as: :item do |id| text id.to_s end
    end
  RUBY

  c, o, e = run_cmd(["--check", "--app", "PathsCliProbeApp", app_file, out_file])
  puts "missing check: code=#{c} err=#{e.include?("does not exist")}"

  c, o, e = run_cmd(["--app", "PathsCliProbeApp", app_file, out_file])
  puts "generate: code=#{c} out=#{o.include?("->")} exists=#{File.file?(out_file)}"

  c, o, e = run_cmd(["--check", "--app", "PathsCliProbeApp", app_file, out_file])
  puts "current check: code=#{c} out=#{o.include?("is current")}"

  File.write(out_file, "# tampered\n")
  c, o, e = run_cmd(["--check", "--app", "PathsCliProbeApp", app_file, out_file])
  puts "stale check: code=#{c} err=#{e.include?("is stale")}"

  c, o, e = run_cmd(["--module", "not_const", app_file, out_file])
  puts "bad module: code=#{c} err=#{e.include?("constant name")}"

  c, o, e = run_cmd(["--bogus"])
  puts "bad flag: code=#{c} err=#{e.include?("unknown option")}"
end
