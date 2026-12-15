# Board: the server PoC app (docs/server-poc.md). Boot and routes; every require is literal.
# The HTML comes from views/*.erb, compiled into views.rb by bin/road-views.
require_relative "../../lib/road"
require_relative "../../lib/road/forms"
require_relative "../../lib/road/paths"
require_relative "paths"
require_relative "repos/posts"
require_relative "view_helpers"
require_relative "views"

class Board < Road
  POSTS = Posts.new
  LATEST = 20

  get "/health" do
    text "ok"
  end

  get "/", as: :home do
    f = form_for()
    html Views.layout(title: "Board") { Views.index(posts: POSTS.latest(LATEST), form: f) }
  end

  get "/posts/:id(int)", as: :post do |id|
    post = POSTS.find(id)
    not_found! unless post
    html Views.layout(title: post.title) { Views.show(post: post) }
  end

  get "/api/posts/:id(int)" do |id|
    post = POSTS.find(id)
    if post
      json post.to_json_text
    else
      status 404
      json "{\"error\":\"not found\"}"
    end
  end

  post "/posts", as: :posts do
    title = (form["title"] || "").strip
    content = (form["body"] || "").strip
    if title.empty? || content.empty?
      status 422
      f = form_for(values: {"title" => title, "body" => content}, errors: ["Title and body are required."])
      html Views.layout(title: "Board") { Views.index(posts: POSTS.latest(LATEST), form: f) }
    else
      id = POSTS.create(title, content)
      redirect BoardPaths.post_path(id), 303
    end
  end

  not_found do
    html Views.layout(title: "Not found") { Views.not_found }
  end
end
