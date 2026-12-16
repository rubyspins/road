<p align="center">
  <img src="docs/assets/spin-road-logo.png" alt="Spin Road" width="160">
</p>

# Spin Road

Road is a small Ruby web framework that runs on CRuby and compiles, unchanged, into one
native executable with [Spinel](https://github.com/matz/spinel). Develop and test on Rack
under CRuby; deploy each app as its own binary with its own HTTP server, Go-style. It aims
to read like Sinatra, cover what Roda apps use, and stay plain enough for an agent to drive.

- **One source, two runtimes:** every feature has a parity probe whose CRuby and native
  output must match byte for byte (`bin/probe`: 37 checks).
- **The Roda features apps use, without metaprogramming:** routes with typed segments,
  `on`/`mount`, filters, JSON returns, cookies, signed sessions and CSRF, `default_headers`,
  CORS, request logs, multipart uploads, static files and precompiled ERB views.
- **Small and constant-memory:** a native app idles at about 3.5 MB RSS, and a 1 GB upload
  and download peaks at 42 MB (`bin/membench`).

## Install

Road is experimental: before 1.0 a minor release may change the API, and RubyGems has only
prereleases so far. Start a new app in local development (Ruby 3.3+):

```sh
gem install spin-road --pre
road new bookstore
cd bookstore
road spin-up
```

Or add the gems directly to an existing Gemfile:

```sh
bundle add spin-road  # then require "road"
bundle add spin-off   # only for Road::SQLite (road/sqlite)
```

Native builds also need Spinel built from the commit in `Road::SPINEL`
(run `road setup` or set `SPINEL_ROOT`; see [DEVELOPING.md](DEVELOPING.md#requirements)).

## Quick start

```ruby
# app.rb
require "road"

class App < Road
  default_headers "x-frame-options" => "DENY"
  log_requests

  get "/hello/:name" do |name|
    text "Hello, #{name}!"
  end

  get "/posts/:id(int)" do |id|
    halt 404, {error: "not_found"} unless id == 1
    {id: id, title: "First post"}            # a Hash is sent as JSON
  end
end
```

On CRuby, with any Rack server (`config.ru`: `require_relative "app"; run App`):

```sh
bundle exec rackup -p 4593
```

Natively, an entry file hands the app to Road's server, and `road-build` compiles it:

```ruby
# server.rb
require_relative "app"
require "road/server"
Road::Server.from_env(App.handler).run         # BIND, PORT, WORKERS, MAX_BODY
```

```sh
SPINEL_ROOT=~/spinel bundle exec road-build server.rb -o build/app
PORT=8080 build/app
```

## Why "Spin Road"?

This project started as an attempt to port a Ruby [Roda](https://roda.jeremyevans.net) app to
[Spinel](https://github.com/matz/spinel). Roda wasn't compatible with Spinel, so we rebuilt the
parts we loved into a small new library. **Road** is a play on **Roda** and **Rails**—because you
end up on the road when you go off rails.

Adding **Spin** was purely about grouping our gems under the `spin-` prefix. Discovering afterward
that [**Spin Road**](https://www.tfu.info/1992/Autobot/Flash/flash.htm) is an actual 1992 G1
Autobot Turbomaster—fast, modular, and red—was an accidental naming blessing (no affiliation, just
serendipity). The character's motto fits the framework a little too well:

> *"Don't blink, I was that blur on the horizon."*

![Spin Road](docs/assets/spin-road-banner.png)

## Documentation

- [Documentation Index](docs/README.md)
- [Getting Started](docs/getting-started.md)
- [App API](docs/road-api.md) (routes, helpers, filters, handlers, uploads, and how they compare with Sinatra and Roda)
- [Deploying many apps](docs/deploy-many-apps.md) (one binary, unit, port and SQLite file per app)
- [Benchmarks](docs/benchmarks.md)
- [Blueprint](docs/blueprint.md) and [Developing](DEVELOPING.md)
- [Changelog](CHANGELOG.md)

## License

MIT; see [LICENSE](LICENSE).
