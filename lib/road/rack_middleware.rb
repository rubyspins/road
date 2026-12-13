# Finds Rack middleware in an app's config.ru, for the developer tools (road doctor,
# road-build). CRuby tooling only; never part of an app.
#
# Middleware wraps the app only under Rack. The native binary serves the Road app
# itself, so a `use Rack::Attack` (rate limiting, CORS, auth) that works on CRuby is
# silently missing natively. Behaviour that must hold on both runtimes belongs inside
# Road: before/after filters and Road's own parts (docs/road-api.md, "Rack middleware").
class Road
  module RackMiddleware
    USE = /\A\s*use\s+([A-Z][\w:]*)/

    # The middleware a config.ru adds, as [line number, constant] pairs; [] when there
    # is no config.ru or it adds none.
    def self.in(dir)
      path = File.join(dir, "config.ru")
      return [] unless File.file?(path)
      found = []
      File.foreach(path).with_index(1) do |line, number|
        match = USE.match(line)
        found << [number, match[1]] if match
      end
      found
    end

    def self.warning(dir)
      found = self.in(dir)
      return nil if found.empty?
      names = found.map { |number, name| "#{name} (config.ru:#{number})" }.join(", ")
      "config.ru adds Rack middleware that the native binary does not run: #{names}. " \
        "Move what must hold on both runtimes into Road filters."
    end
  end
end
