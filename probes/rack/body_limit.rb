# CRuby only: per-route body limits under Rack. A stated Content-Length over the route's
# max_body is answered 413 before anything runs; a body without one (chunked, which Puma
# passes on as rack.input) is read up to the limit and refused past it. Routes without
# max_body keep Rack's behaviour: no limit from Road. Run: ruby probes/rack/body_limit.rb
require "stringio"
require_relative "../../lib/road"

$runs = 0

class RackLimits < Road
  before { $runs += 1 }

  post "/upload", max_body: 3000 do
    {bytes: body.bytesize}
  end

  post "/other" do
    {bytes: body.bytesize}
  end
end

def call(path, body, length: body.bytesize)
  env = {"REQUEST_METHOD" => "POST", "PATH_INFO" => path, "QUERY_STRING" => "", "rack.input" => StringIO.new(body)}
  env["CONTENT_LENGTH"] = length.to_s if length
  before = $runs
  status, _headers, chunks = RackLimits.call(env)
  "#{status} #{chunks.join} (route runs: #{$runs - before})"
end

puts "exactly the limit: #{call("/upload", "a" * 3000)}"
puts "one byte over: #{call("/upload", "a" * 3001)}"
puts "stated length over, short body: #{call("/upload", "a" * 10, length: 5000)}"
puts "chunked within the limit: #{call("/upload", "a" * 3000, length: nil)}"
puts "chunked one byte over: #{call("/upload", "a" * 3001, length: nil)}"
puts "no max_body, 100 KiB: #{call("/other", "a" * 102_400)}"
begin
  Class.new(Road) { post("/x", max_body: -1) { nil } }
rescue ArgumentError => e
  puts "max_body: -1: #{e.message}"
end
