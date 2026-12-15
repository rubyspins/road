# frozen_string_literal: true

# Road follows Semantic Versioning (https://semver.org): MAJOR for breaking changes to
# the app-facing API (routes, Request, Response, Road::Server, Road::SQLite), MINOR for
# compatible features, PATCH for fixes. Before 1.0.0, MINOR may break. Record each
# release in CHANGELOG.md and cut it with bin/release, which tags vX.Y.Z.
class Road
  VERSION = "0.7.2.pre1"
  # The Spinel revision this release is verified on: bin/probe tests against it and
  # bin/road-build refuses any other.
  SPINEL = "befde675d60c2da3b7c79623d037a88dc299922a"
end
