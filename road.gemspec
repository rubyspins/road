require_relative "lib/road/version"

# Ruby on Road ships as the gem "road", the way Rails ships as "rails".
Gem::Specification.new do |s|
  s.name = "road"
  s.version = Road::VERSION
  s.summary = "Ruby on Road: a small web framework that runs on CRuby and compiles to a native binary with Spinel"
  s.description = "Routes, filters, JSON, cookies, sessions, CORS, uploads and an HTTP/1.1 server, written " \
                  "without metaprogramming so one app runs on Rack under CRuby and builds into one native " \
                  "executable with Spinel (bin/road-build). Road::SQLite needs the spin-off gem."
  s.authors = ["Ruby on Road contributors"]
  s.license = "MIT"
  s.homepage = "https://github.com/shogi-dojo/road"
  s.metadata = {"changelog_uri" => "https://github.com/shogi-dojo/road/blob/main/CHANGELOG.md",
                "source_code_uri" => "https://github.com/shogi-dojo/road"}
  # road new copies the starter's files, as its FILES list names them.
  starter = File.readlines(File.join(__dir__, "examples/starter/FILES"), chomp: true)
                .reject { |line| line.empty? || line.start_with?("#") }.map { |file| "examples/starter/#{file}" }
  s.files = Dir["lib/**/*.rb"] + ["bin/road", "bin/road-build", "bin/road-views", "README.md", "CHANGELOG.md", "LICENSE",
                                  "examples/starter/FILES"] + starter
  s.bindir = "bin"
  s.executables = ["road", "road-build", "road-views"]
  s.required_ruby_version = ">= 3.3"
  # Optional: road/sqlite requires "spinoff/sqlite". Apps that use it add gem "spin-off", ">= 0.8.3", "< 0.9".
end
