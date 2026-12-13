# CRuby only: road doctor and road-build warn about Rack middleware in config.ru, which
# the native binary never runs (lib/road/rack_middleware.rb). Run: ruby probes/rack/middleware_warning.rb
require "tmpdir"
require_relative "../../lib/road/rack_middleware"

Dir.mktmpdir do |dir|
  puts "no config.ru: #{Road::RackMiddleware.warning(dir).inspect}"
  File.write(File.join(dir, "config.ru"), "require_relative \"app\"\nrun App\n")
  puts "no middleware: #{Road::RackMiddleware.warning(dir).inspect}"
  File.write(File.join(dir, "config.ru"), <<~RU)
    require_relative "app"
    # use Commented::Out
    use Rack::Attack
      use Rack::Deflater, if: ->(*) { true }
    run App
  RU
  puts "found: #{Road::RackMiddleware.in(dir).inspect}"
  puts Road::RackMiddleware.warning(dir)
end
