# Parity probe for road/paths: generated path helper methods (no runtime define_method),
# Road.query_component encoding on path segments, splats, and queries, hostile input
# safety, route round-trips, and generator conflict checks.
require_relative "../../lib/road"
require_relative "../../lib/road/paths"
require_relative "../../lib/road/optional_routes"
require_relative "../../lib/road/testing"

class PathsApp < Road
  get "/workshops", as: :workshops do
    text "list q=#{query["q"]} page=#{query["page"]}"
  end

  post "/workshops", as: :workshops do
    text "create"
  end

  on "/workshops" do
    get "/:id(int)", as: :workshop do |id|
      text "show #{id}"
    end

    get "/:id(int)/edit", as: :edit_workshop do |id|
      text "edit #{id}"
    end
  end

  get "/tags/:slug", as: :tag do |slug|
    text "tag #{slug}"
  end

  get "/files/*path", as: :file do |path|
    text "file #{path}"
  end

  get "/posts/:id(int)(.:format)", as: :post do |id, format|
    text "post #{id} fmt=#{format.inspect}"
  end

  get "/archive(/:year(int)(/:month(int)))(.:format)", as: :archive do |year, month, format|
    text "archive y=#{year.inspect} m=#{month.inspect} fmt=#{format.inspect}"
  end
end

# Generated output shape (matches what `road paths` emits; compiles natively with Spinel).
module GeneratedPaths
  # /archive(/:year(int)(/:month(int)))(.:format)
  def self.archive_path(year = nil, month = nil, format = nil, query = nil)
    __path = "/archive#{year.nil? ? "" : "/#{Road::Paths.segment(year)}#{month.nil? ? "" : "/#{Road::Paths.segment(month)}"}"}#{format.nil? ? "" : ".#{Road::Paths.segment(format)}"}"
    query ? Road::Paths.with_query(__path, query) : __path
  end

  # /workshops/:id(int)/edit
  def self.edit_workshop_path(id, query = nil)
    path = "/workshops/#{Road::Paths.segment(id)}/edit"
    query ? Road::Paths.with_query(path, query) : path
  end

  # /files/*path
  def self.file_path(path, query = nil)
    __path = "/files/#{Road::Paths.splat(path)}"
    query ? Road::Paths.with_query(__path, query) : __path
  end

  # /posts/:id(int)(.:format)
  def self.post_path(id, format = nil, query = nil)
    __path = "/posts/#{Road::Paths.segment(id)}#{format.nil? ? "" : ".#{Road::Paths.segment(format)}"}"
    query ? Road::Paths.with_query(__path, query) : __path
  end

  # /tags/:slug
  def self.tag_path(slug, query = nil)
    path = "/tags/#{Road::Paths.segment(slug)}"
    query ? Road::Paths.with_query(path, query) : path
  end

  # /workshops/:id(int)
  def self.workshop_path(id, query = nil)
    path = "/workshops/#{Road::Paths.segment(id)}"
    query ? Road::Paths.with_query(path, query) : path
  end

  # /workshops
  def self.workshops_path(query = nil)
    path = "/workshops"
    query ? Road::Paths.with_query(path, query) : path
  end
end

puts "=== generated ==="
puts Road::Paths.generate(PathsApp.router, "GeneratedPaths")
puts "=== calls ==="
puts "workshops: #{GeneratedPaths.workshops_path}"
puts "workshops query: #{GeneratedPaths.workshops_path("q" => "a+b &雪", "page" => 2, "empty" => nil)}"
puts "workshop: #{GeneratedPaths.workshop_path(42)}"
puts "edit: #{GeneratedPaths.edit_workshop_path(42)}"
puts "tag hostile: #{GeneratedPaths.tag_path("../admin?x=1#frag")}"
puts "file splat: #{GeneratedPaths.file_path("docs/a b/c+d.txt")}"

# Round-trip generated URLs through the router
client = Road::Testing::Client.new(PathsApp)
[
  GeneratedPaths.workshops_path("q" => "a+b &雪", "page" => 2),
  GeneratedPaths.workshop_path(42),
  GeneratedPaths.edit_workshop_path(42),
  GeneratedPaths.tag_path("a+b &雪"),
  GeneratedPaths.file_path("docs/a b/c+d.txt"),
  GeneratedPaths.post_path(42),
  GeneratedPaths.post_path(42, "json"),
  GeneratedPaths.archive_path,
  GeneratedPaths.archive_path(2026),
  GeneratedPaths.archive_path(2026, 12, "json")
].each do |url|
  res = client.get(url)
  puts "round-trip #{url}: #{res.status} #{res.body}"
end

# Refusals on empty/nil segments and conflicting names
[
  ["empty segment", -> { Road::Paths.segment("") }],
  ["nil segment", -> { Road::Paths.segment(nil) }],
  ["empty splat part", -> { Road::Paths.splat("a//b") }],
  ["bad module", -> { Road::Paths.generate(PathsApp.router, "bad") }]
].each do |label, fn|
  begin
    fn.call
    puts "#{label}: UNEXPECTED PASS"
  rescue ArgumentError => e
    puts "#{label}: #{e.message}"
  end
end

class ClashApp < Road
  get "/a", as: :dup do text "a" end
  get "/b", as: :dup do text "b" end
end

begin
  Road::Paths.generate(ClashApp.router)
rescue ArgumentError => e
  puts "clash: #{e.message}"
end
