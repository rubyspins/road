# frozen_string_literal: true

# Road follows Semantic Versioning (https://semver.org): MAJOR for breaking changes to
# the app-facing API (routes, Request, Response, Road::Server, Road::SQLite), MINOR for
# compatible features, PATCH for fixes. Before 1.0.0, MINOR may break. Record each
# release in CHANGELOG.md and cut it with bin/release, which tags vX.Y.Z.
class Road
  VERSION = "0.8.4.dev"
  # The Spinel revision and trusted repository this release is verified on: road setup
  # fetches only from SPINEL_REPO and verifies HEAD == SPINEL before building; bin/probe
  # tests against it and bin/road-build refuses any other.
  SPINEL = "a4164a094c807d12bd9dbe0180b33fbdd994b3f8"
  SPINEL_REPO = "https://github.com/rubyspins/spinel.git"
end
