# `road generate resource NAME FIELD:TYPE... [--html] [--dry-run]`: generates an editable
# CRUD resource in an app made by `road new`: a numbered Spinoff migration, a Spinoff::Model
# with literal columns and explicit permitted fields, mounted Road routes (JSON by default,
# or HTML forms using Road views and CSRF with --html), and CRuby + native tests.
# Preflights every destination and writes every file atomically through Road::FileBatch.
# CRuby only, never required by an app.
require "json"
require_relative "file_batch"
require_relative "migration_plan"
require_relative "resource_field"
require_relative "template"

class Road
  module ResourceCommand
    NAME = /\A[a-z][a-z0-9_]{0,39}\z/
    RESERVED = %w[
      road spinoff spin_off rack puma sqlite3 json test app bin db build lib config server
      object kernel class module string integer float boolean date datetime time hash array
      views routes models record model
    ].freeze

    def self.help(program = "road generate resource")
      <<~TEXT
        #{program} NAME FIELD:TYPE... [--html] [--dry-run]
          In an app made by road new (run it in the app's directory): adds a numbered Spinoff
          migration, a Spinoff::Model under models/, mounted routes under routes/, and tests
          under test/ (run by road test on CRuby and natively), and mounts the routes in app.rb.
          NAME is singular snake_case (for example article -> articles). Supported types:
          #{ResourceField::TYPES.join(", ")} (add :optional for nullable, for example summary:text:optional).
          --html generates HTML forms using Road views (views/ and views.rb) and CSRF protection
          instead of JSON routes. --dry-run lists every change and writes nothing. Generated write
          routes have no authorization: add an app filter before exposing them.
      TEXT
    end

    def self.pluralize(name)
      return "#{name}es" if name.match?(/(?:s|x|z|ch|sh)\z/)
      return "#{name[0..-2]}ies" if name.match?(/[^aeiou]y\z/)
      "#{name}s"
    end

    def self.camel(name) = name.split("_").map(&:capitalize).join

    def self.run(argv, program = "road generate resource", out = $stdout, err = $stderr)
      dry = false
      html = false
      positional = []
      args = argv.dup
      until args.empty?
        arg = args.shift
        case arg
        when "-h", "--help"
          out.print help(program)
          return 0
        when "--dry-run" then dry = true
        when "--html" then html = true
        when /\A-/
          err.puts "road: unknown option #{arg}"
          err.puts "road: usage: #{help(program).lines.first.strip}"
          return 2
        else
          positional << arg
        end
      end

      name = positional.shift
      if name.nil?
        err.puts "road: usage: #{help(program).lines.first.strip}"
        return 2
      end
      unless NAME.match?(name)
        err.puts "road: a resource name is singular lowercase letters, digits and _, starting with a letter, up to 40 (got #{name.inspect})"
        return 2
      end
      if RESERVED.include?(name)
        err.puts "road: resource name #{name.inspect} is reserved: choose another"
        return 2
      end
      fields, problem = ResourceField.parse_all(positional)
      if problem
        err.puts "road: #{problem}"
        return 2
      end

      generate(name, fields, html: html, dry: dry, out: out, err: err)
    end

    def self.generate(name, fields, html:, dry:, out:, err:)
      dir = File.join("db", "migrations")
      index = File.join("db", "migrations.rb")
      app_path = "app.rb"
      unless File.file?(index)
        return refuse(err, "no #{index} here: run this in the directory of an app made by road new")
      end
      unless File.readable?(index)
        return refuse(err, "cannot read #{index}: check its permissions")
      end
      unless File.file?(app_path)
        return refuse(err, "no #{app_path} here: run this in the directory of an app made by road new")
      end
      unless File.readable?(app_path)
        return refuse(err, "cannot read #{app_path}: check its permissions")
      end

      File.open(index, "r:UTF-8") do |file|
        file.flock(File::LOCK_EX)
        return refuse(err, "#{index} changed during generation: retry the command") unless File.identical?(file, index)
        plan_and_write(name, fields, html: html, dry: dry, dir: dir, index: index,
                       index_text: file.read, app_path: app_path, out: out, err: err)
      end
    rescue SystemCallError, IOError => e
      refuse(err, "cannot inspect app files (#{e.message}): check directory permissions")
    end

    def self.plan_and_write(name, fields, html:, dry:, dir:, index:, index_text:, app_path:, out:, err:)
      plural = pluralize(name)
      model_class = camel(name)
      routes_class = "#{camel(plural)}Routes"
      migration_name = "create_#{plural}"

      plan, problem = MigrationPlan.make(migration_name, index_text, dir: dir, index: index)
      return refuse(err, problem) if problem

      app_text = File.read(app_path, encoding: "UTF-8")
      app_info, problem = inspect_app(app_text, name: name, plural: plural,
                                      model_class: model_class, routes_class: routes_class)
      return refuse(err, problem) if problem

      model_path = File.join("models", "#{name}.rb")
      routes_path = File.join("routes", "#{plural}.rb")
      test_path = File.join("test", "#{plural}_test.rb")

      needed_dirs = []
      needed_dirs << dir if plan.make_dir?
      needed_dirs.concat(%w[models routes test])
      needed_dirs.concat(["views", File.join("views", plural)]) if html
      needed_dirs.each do |d|
        return refuse(err, "#{d} is a file, not a directory: move it away, then run this again") if File.exist?(d) && !File.directory?(d)
      end

      creates = []
      creates << [plan.path, render_migration(plan, plural, fields)]
      creates << [model_path, render_model(model_class, plural, app_info[:app_module], fields, html: html)]
      creates << [routes_path, html ? render_html_routes(routes_class, model_class, plural, fields) : render_json_routes(routes_class, model_class, plural)]
      creates << [test_path, html ? render_html_test(model_class, plural, app_info, fields) : render_json_test(model_class, plural, app_info, fields)]

      views_replace = nil
      if html
        return refuse(err, "views.rb is a directory, not a file: move it away, then run this again") if File.directory?("views.rb")
        layout_path = File.join("views", "layout.erb")
        new_views = {
          File.join(plural, "index.erb") => render_index_erb(model_class, plural, fields),
          File.join(plural, "show.erb") => render_show_erb(model_class, plural, fields),
          File.join(plural, "form.erb") => render_form_erb(plural, fields)
        }
        new_views["layout.erb"] = render_layout_erb(app_info[:app_module]) unless File.exist?(layout_path)
        new_views.keys.sort.each do |rel|
          creates << [File.join("views", rel), new_views[rel]]
        end
        compiled_views, problem = compile_views_with(new_views)
        return refuse(err, problem) if problem
        if File.exist?("views.rb")
          views_replace = ["views.rb", File.read("views.rb", encoding: "UTF-8"), compiled_views]
        else
          creates << ["views.rb", compiled_views]
        end
      end

      existing = creates.map(&:first).select { |path| File.exist?(path) }
      unless existing.empty?
        return refuse(err, "destination already exists: #{existing.join(", ")}. Remove or rename it before running again")
      end

      new_app_text = patch_app(app_text, app_info, name: name, plural: plural,
                               routes_class: routes_class, html: html)

      dirs_to_create = needed_dirs.reject { |d| File.directory?(d) }
      report = lambda do |verb_create, verb_update|
        dirs_to_create.each { |d| out.puts "#{verb_create} #{d}/" }
        creates.each { |path, _| out.puts "#{verb_create} #{path}" }
        out.puts "#{verb_update} #{index}: #{plan.line.strip}"
        out.puts "#{verb_update} #{app_path}: mount \"/#{plural}\", #{routes_class}"
        out.puts "#{verb_update} views.rb" if views_replace
      end
      if dry
        report.call("would create", "would update")
        return 0
      end

      batch = FileBatch.new
      dirs_to_create.each { |d| batch.mkdir(d) }
      creates.each { |path, text| batch.create(path, text) }
      batch.replace(index, index_text, plan.index_text)
      batch.replace(app_path, app_text, new_app_text)
      batch.replace(*views_replace) if views_replace
      begin
        batch.commit
      rescue FileBatch::Changed, SystemCallError, IOError => e
        return refuse(err, "could not write resource (#{e.message}); nothing changed. Check file permissions, then run this again")
      end
      report.call("create", "update")
      out.puts "next: road db migrate && road test"
      0
    end

    def self.refuse(err, message, status = 1)
      err.puts "road: #{message}"
      status
    end

    # Reads app.rb to locate the app module (holding .db), the Road subclass, its DB env var,
    # and checks for collisions with the resource being generated.
    def self.inspect_app(text, name:, plural:, model_class:, routes_class:)
      return [nil, "app.rb must be UTF-8: fix its encoding"] unless text.valid_encoding?
      app_module = text[/^module ([A-Z][A-Za-z0-9_]*)\b/, 1]
      unless app_module && text.match?(/^\s*def self\.db\b/)
        return [nil, "app.rb must define an app module with `def self.db` (as road new writes it)"]
      end
      app_class = text[/^class ([A-Z][A-Za-z0-9_]*) < Road\b/, 1]
      unless app_class
        return [nil, "app.rb must define `class <Name> < Road` (as road new writes it)"]
      end
      if model_class == app_module || model_class == app_class || model_class == "Views"
        return [nil, "resource class #{model_class} clashes with #{app_module}/#{app_class}/Views: choose another name"]
      end
      if routes_class == app_module || routes_class == app_class || routes_class == "Views"
        return [nil, "routes class #{routes_class} clashes with #{app_module}/#{app_class}/Views: choose another name"]
      end
      if text.match?(%r{^\s*(?:mount|on)\s+["']/#{Regexp.escape(plural)}["']})
        return [nil, "app.rb already routes /#{plural}: choose another resource name"]
      end
      if text.include?(%(require_relative "models/#{name}")) || text.include?(%(require_relative "routes/#{plural}"))
        return [nil, "app.rb already requires #{name}/#{plural}: remove it or choose another name"]
      end
      db_env = text[/ENV\.fetch\(\s*["']([A-Z][A-Z0-9_]+)["']/, 1] || "#{app_module.upcase}_DB"
      [{app_module: app_module, app_class: app_class, db_env: db_env}, nil]
    end

    # Inserts literal requires, optional sessions setup and `mount "/<plural>", <RoutesClass>`
    # into app.rb without disturbing user edits.
    def self.patch_app(text, app_info, name:, plural:, routes_class:, html:)
      lines = text.lines
      app_class_idx = lines.index { |l| l.match?(/^class #{Regexp.escape(app_info[:app_class])} < Road\b/) }

      top_reqs = ['require "spinoff/model"']
      if html
        top_reqs << 'require "road/session"'
        top_reqs << 'require "road/forms"'
        top_reqs << 'require_relative "views"'
      end
      missing_top = top_reqs.reject { |req| lines.any? { |l| l.strip == req } }
      unless missing_top.empty?
        first_def = lines.index { |l| l.match?(/^(?:module|class)\s+/) } || app_class_idx
        last_req = (0...first_def).to_a.reverse.find { |i| lines[i].match?(/^require(?:_relative)?\s+/) }
        insert_at = last_req ? last_req + 1 : 0
        lines.insert(insert_at, *missing_top.map { |r| "#{r}\n" })
      end

      app_class_idx = lines.index { |l| l.match?(/^class #{Regexp.escape(app_info[:app_class])} < Road\b/) }
      res_reqs = [%(require_relative "models/#{name}"\n), %(require_relative "routes/#{plural}"\n)]
      # Attach to an existing resource require block right above class, or open one with a blank line.
      prev = app_class_idx - 1
      prev -= 1 while prev >= 0 && lines[prev].strip.empty?
      if prev >= 0 && lines[prev].match?(%r{\Arequire_relative "routes/})
        lines.insert(prev + 1, *res_reqs)
      else
        lines.insert(app_class_idx, *res_reqs, "\n")
      end

      app_class_idx = lines.index { |l| l.match?(/^class #{Regexp.escape(app_info[:app_class])} < Road\b/) }
      class_end_idx = ((app_class_idx + 1)...lines.length).find { |i| lines[i].match?(/^end\b/) } || lines.length - 1
      class_body = lines[app_class_idx..class_end_idx]

      if html && class_body.none? { |l| l.match?(/^\s*(?:sessions|server_sessions)\b/) }
        session_lines = [
          "  # Set SESSION_SECRET (>= 32 bytes) in production.\n",
          "  sessions secret: ENV.fetch(\"SESSION_SECRET\", \"development-only-change-SESSION_SECRET-in-production\")\n",
          "\n"
        ]
        lines.insert(app_class_idx + 1, *session_lines)
        class_end_idx += session_lines.length
      end

      not_found_idx = ((app_class_idx + 1)...class_end_idx).find { |i| lines[i].match?(/^\s*not_found\b/) }
      anchor = not_found_idx || class_end_idx
      mount_line = %(  mount "/#{plural}", #{routes_class}\n)
      prev = anchor - 1
      prev -= 1 while prev > app_class_idx && lines[prev].strip.empty?
      if prev > app_class_idx && lines[prev].match?(/^\s*mount\s+/)
        lines.insert(prev + 1, mount_line)
      else
        insertion = []
        insertion << "\n" if prev > app_class_idx && anchor == prev + 1
        insertion << mount_line
        insertion << "\n" if not_found_idx && lines[anchor - 1].strip != ""
        lines.insert(anchor, *insertion)
      end

      lines.join
    end

    def self.compile_views_with(new_views)
      sources = {}
      if File.directory?("views")
        Dir.glob("**/*.erb", base: "views").sort.each do |rel|
          sources[rel] = File.read(File.join("views", rel), encoding: "UTF-8")
        end
      end
      new_views.each { |rel, text| sources[rel] = text }
      [Template.compile_sources(sources, "views", "Views"), nil]
    rescue ArgumentError => e
      [nil, "cannot compile views (#{e.message})"]
    end

    def self.render_migration(plan, plural, fields)
      body = [
        "schema.create_table(:#{plural}) do |t|",
        "  t.primary_key :id",
        *fields.map { |f| "  #{f.migration_line}" },
        "end"
      ]
      plan.source(body)
    end

    def self.render_model(model_class, plural, app_module, fields, html:)
      permitted = fields.map { |f| f.name.inspect }.join(", ")
      col_lines = fields.map { |f| "  #{f.column_line}" }.join("\n")
      api_pairs = ["id: id", *fields.map { |f| "#{f.name}: #{f.api_expr}" }].join(", ")
      validate_lines = fields.select { |f| f.required? && (f.type == :string || f.type == :text) }.map do |f|
        "    errors.add(:#{f.name}, \"is required\") if #{f.name}.is_a?(String) && #{f.name}.strip.empty?"
      end
      validate_block = if validate_lines.empty?
                         ""
                       else
                         "\n  def validate\n#{validate_lines.join("\n")}\n  end\n"
                       end
      permit_body = fields.flat_map(&:permit_json_lines).join("\n")
      form_methods = if html
                       permit_form_body = fields.flat_map(&:permit_form_lines).join("\n")
                       form_pairs = fields.map { |f| "#{f.name.inspect} => #{f.form_value_expr}" }.join(", ")
                       <<~RUBY

                         # Picks only PERMITTED keys from HTML form params (ignoring _csrf); returns [attrs, errors].
                         def self.permit_form(form, partial: false)
                           return [{}, {"body" => "must be a form submission"}] unless form.is_a?(Hash)
                           unknown = form.keys.reject { |key| key == "_csrf" || PERMITTED.include?(key) }
                           unless unknown.empty?
                             fields = {}
                             unknown.each { |key| fields[key] = "is not permitted" }
                             return [{}, fields]
                           end
                           attrs = {}
                           fields = {}
                       #{permit_form_body}
                           [attrs, fields]
                         end

                         def self.form_values(record)
                           {#{form_pairs}}
                         end
                       RUBY
                     else
                       ""
                     end

      <<~RUBY
        # #{model_class}: editable Spinoff::Model for the #{plural} table.
        # Columns stay literal so CRuby and Spinel native builds share the same file.
        class #{model_class} < Spinoff::Model
          PERMITTED = [#{permitted}].freeze

          def self.db = #{app_module}.db

          table :#{plural}
          column :id, :integer
        #{col_lines}
        #{validate_block}
          def to_api
            {#{api_pairs}}
          end

          # Picks only PERMITTED keys from a JSON Hash; returns [attrs, errors].
          # Unknown keys are refused so unpermitted fields cannot be silently ignored or written.
          def self.permit(body, partial: false)
            return [{}, {"body" => "must be a JSON object"}] unless body.is_a?(Hash)
            unknown = body.keys.reject { |key| PERMITTED.include?(key) }
            unless unknown.empty?
              fields = {}
              unknown.each { |key| fields[key] = "is not permitted" }
              return [{}, fields]
            end
            attrs = {}
            fields = {}
        #{permit_body}
            [attrs, fields]
          end
        #{form_methods}
          def self.error_fields(record)
            fields = {}
            (PERMITTED + ["base"]).each do |name|
              msgs = record.errors.on(name)
              fields[name] = msgs.join(", ") unless msgs.empty?
            end
            fields
          end
        end
      RUBY
    end

    def self.render_json_routes(routes_class, model_class, plural)
      <<~RUBY
        # #{routes_class}: editable JSON CRUD routes mounted at /#{plural}.
        # Add app authorization (for example a `before` filter) before exposing write routes publicly.
        class #{routes_class} < Road
          get "" do
            #{model_class}.order(:id).all.map { |record| record.to_api }
          end

          get "/:id(int)" do |id|
            record = #{model_class}[id]
            halt 404, {error: "not_found"} if record.nil?
            record.to_api
          end

          post "" do
            attrs, fields = #{model_class}.permit(json_body)
            halt 422, {error: "invalid", fields: fields} unless fields.empty?
            record = #{model_class}.new(attrs)
            halt 422, {error: "invalid", fields: #{model_class}.error_fields(record)} unless record.valid?
            record.save
            status 201
            record.to_api
          end

          patch "/:id(int)" do |id|
            record = #{model_class}[id]
            halt 404, {error: "not_found"} if record.nil?
            attrs, fields = #{model_class}.permit(json_body, partial: true)
            halt 422, {error: "invalid", fields: fields} unless fields.empty?
            record.set(attrs)
            halt 422, {error: "invalid", fields: #{model_class}.error_fields(record)} unless record.valid?
            record.save
            record.to_api
          end

          put "/:id(int)" do |id|
            record = #{model_class}[id]
            halt 404, {error: "not_found"} if record.nil?
            attrs, fields = #{model_class}.permit(json_body, partial: false)
            halt 422, {error: "invalid", fields: fields} unless fields.empty?
            record.set(attrs)
            halt 422, {error: "invalid", fields: #{model_class}.error_fields(record)} unless record.valid?
            record.save
            record.to_api
          end

          delete "/:id(int)" do |id|
            record = #{model_class}[id]
            halt 404, {error: "not_found"} if record.nil?
            record.destroy
            status 204
            nil
          end
        end
      RUBY
    end

    def self.render_html_routes(routes_class, model_class, plural, _fields)
      title_plural = camel(plural)
      <<~RUBY
        # #{routes_class}: editable HTML CRUD routes mounted at /#{plural} with CSRF protection.
        # Add app authorization (for example a `before` filter) before exposing write routes publicly.
        class #{routes_class} < Road
          csrf_protection

          get "" do
            records = #{model_class}.order(:id).all
            tag = csrf_tag
            html Views.layout(title: #{title_plural.inspect}) { Views.#{plural}_index(records: records, csrf_tag: tag) }
          end

          get "/new" do
            f = form_for(values: {}, errors: {})
            html Views.layout(title: "New #{model_class}") { Views.#{plural}_form(form: f, action: "/#{plural}", heading: "New #{model_class}", submit_label: "Create") }
          end

          post "" do
            attrs, fields = #{model_class}.permit_form(form)
            if !fields.empty?
              status 422
              f = form_for(values: form, errors: fields)
              html Views.layout(title: "New #{model_class}") { Views.#{plural}_form(form: f, action: "/#{plural}", heading: "New #{model_class}", submit_label: "Create") }
            else
              record = #{model_class}.new(attrs)
              if !record.valid?
                status 422
                f = form_for(values: form, errors: #{model_class}.error_fields(record))
                html Views.layout(title: "New #{model_class}") { Views.#{plural}_form(form: f, action: "/#{plural}", heading: "New #{model_class}", submit_label: "Create") }
              else
                record.save
                redirect "/#{plural}/\#{record.id}", 303
              end
            end
          end

          get "/:id(int)" do |id|
            record = #{model_class}[id]
            halt 404, "Not found" if record.nil?
            tag = csrf_tag
            html Views.layout(title: "#{model_class} \#{record.id}") { Views.#{plural}_show(record: record, csrf_tag: tag) }
          end

          get "/:id(int)/edit" do |id|
            record = #{model_class}[id]
            halt 404, "Not found" if record.nil?
            f = form_for(values: #{model_class}.form_values(record), errors: {})
            html Views.layout(title: "Edit #{model_class} \#{record.id}") { Views.#{plural}_form(form: f, action: "/#{plural}/\#{record.id}", heading: "Edit #{model_class} \#{record.id}", submit_label: "Save") }
          end

          post "/:id(int)" do |id|
            record = #{model_class}[id]
            halt 404, "Not found" if record.nil?
            attrs, fields = #{model_class}.permit_form(form)
            if !fields.empty?
              status 422
              f = form_for(values: form, errors: fields)
              html Views.layout(title: "Edit #{model_class} \#{record.id}") { Views.#{plural}_form(form: f, action: "/#{plural}/\#{record.id}", heading: "Edit #{model_class} \#{record.id}", submit_label: "Save") }
            else
              record.set(attrs)
              if !record.valid?
                status 422
                f = form_for(values: form, errors: #{model_class}.error_fields(record))
                html Views.layout(title: "Edit #{model_class} \#{record.id}") { Views.#{plural}_form(form: f, action: "/#{plural}/\#{record.id}", heading: "Edit #{model_class} \#{record.id}", submit_label: "Save") }
              else
                record.save
                redirect "/#{plural}/\#{record.id}", 303
              end
            end
          end

          post "/:id(int)/delete" do |id|
            record = #{model_class}[id]
            halt 404, "Not found" if record.nil?
            record.destroy
            redirect "/#{plural}", 303
          end
        end
      RUBY
    end

    def self.render_layout_erb(app_module)
      <<~ERB
        <%# locals: (title:) %>
        <!doctype html>
        <html lang="en">
        <head>
          <meta charset="utf-8">
          <title><%= title %> · #{app_module}</title>
        </head>
        <body>
          <main><%= yield %></main>
        </body>
        </html>
      ERB
    end

    def self.render_index_erb(model_class, plural, fields)
      title_plural = camel(plural)
      first_field = fields.first
      summary_expr = first_field.type == :date || first_field.type == :datetime ? "record.stored(#{first_field.name.inspect})" : "record.#{first_field.name}"
      <<~ERB
        <%# locals: (records:, csrf_tag:) %>
        <h1>#{title_plural}</h1>
        <p><a href="/#{plural}/new">New #{model_class}</a></p>
        <ul>
        <% records.each do |record| %>
          <li>
            <a href="/#{plural}/<%= record.id %>"><%= #{summary_expr} %></a>
            <form method="post" action="/#{plural}/<%= record.id %>/delete">
              <%== csrf_tag %>
              <button type="submit">Delete</button>
            </form>
          </li>
        <% end %>
        </ul>
      ERB
    end

    def self.render_show_erb(model_class, plural, fields)
      dt_dd = fields.map do |f|
        val_expr = case f.type
                   when :date, :datetime then "record.stored(#{f.name.inspect})"
                   when :json then "record.#{f.name}.nil? ? \"\" : JSON.generate(record.#{f.name})"
                   else "record.#{f.name}"
                   end
        "  <dt>#{f.label}</dt><dd><%= #{val_expr} %></dd>"
      end.join("\n")
      <<~ERB
        <%# locals: (record:, csrf_tag:) %>
        <h1>#{model_class} #<%= record.id %></h1>
        <dl>
        #{dt_dd}
        </dl>
        <p><a href="/#{plural}/<%= record.id %>/edit">Edit</a> · <a href="/#{plural}">Back</a></p>
        <form method="post" action="/#{plural}/<%= record.id %>/delete">
          <%== csrf_tag %>
          <button type="submit">Delete</button>
        </form>
      ERB
    end

    def self.render_form_erb(plural, fields)
      controls = fields.map(&:form_control_erb).join("\n")
      <<~ERB
        <%# locals: (form:, action:, heading:, submit_label:) %>
        <h1><%= heading %></h1>
        <%== form.errors_summary %>
        <%== form.open(action, method: "post") %>
        #{controls}
          <%== form.submit(submit_label) %>
        <%== form.close %>
        <p><a href="/#{plural}">Back</a></p>
      ERB
    end

    def self.render_json_test(model_class, plural, app_info, fields)
      app_module = app_info[:app_module]
      app_class = app_info[:app_class]
      db_env = app_info[:db_env]

      create_hash = {}
      fields.each { |f| create_hash[f.name] = f.sample_create }
      first = fields.first
      update_hash = {first.name => first.sample_update}
      expected_created = {"id" => 1}.merge(create_hash)
      expected_updated = expected_created.merge(update_hash)
      unknown_hash = create_hash.merge("unexpected_field" => "nope")

      invalid_target = fields.find { |f| !f.null? || f.type != :json }
      invalid_body, invalid_key = if invalid_target
                                    [JSON.generate(create_hash.merge(invalid_target.name => invalid_target.sample_invalid_json)),
                                     invalid_target.name]
                                  else
                                    ["[]", "body"]
                                  end

      <<~RUBY
        # #{model_class} CRUD test: runs on CRuby and as a native binary via bin/check.
        require_relative "../app"
        require "road/testing"

        $failures = 0

        def check(label, actual, expected)
          ok = actual == expected
          $failures += 1 unless ok
          puts "\#{ok ? "ok  " : "FAIL"} \#{label}: \#{actual}\#{ok ? "" : " (expected \#{expected})"}"
        end

        path = ENV.fetch(#{db_env.inspect}, "build/#{plural}_test.sqlite3")
        Dir.mkdir("build") if path.start_with?("build/") && !Dir.exist?("build")
        [path, "\#{path}-wal", "\#{path}-shm"].each { |f| File.delete(f) if File.exist?(f) }
        #{app_module}.path = path
        latest = Spinoff.migrations.map { |m| m.version }.max
        check "migrate to the latest version", #{app_module}.migrate, latest
        check "every migration file is in db/migrations.rb", Spinoff::Migrator.missing("db/migrations").length, 0
        check "models match schema", Spinoff::Model.problems, []

        client = Road::Testing::Client.new(#{app_class})
        json = {"Content-Type" => "application/json"}

        empty_list = client.get("/#{plural}")
        check "list empty", "\#{empty_list.status} \#{empty_list.body}", "200 []"

        created = client.request("POST", "/#{plural}", headers: json, body: #{JSON.generate(create_hash).inspect})
        check "create", created.status, 201
        check "create body", JSON.parse(created.body), #{expected_created.inspect}

        listed = client.get("/#{plural}")
        check "list", listed.status, 200
        check "list body", JSON.parse(listed.body), [#{expected_created.inspect}]

        shown = client.get("/#{plural}/1")
        check "show", shown.status, 200
        check "show body", JSON.parse(shown.body), #{expected_created.inspect}

        missing = client.get("/#{plural}/999")
        check "missing id", "\#{missing.status} \#{missing.body}", '404 {"error":"not_found"}'

        bad_id = client.get("/#{plural}/not-an-id")
        check "typed id rejects non-integer", bad_id.status, 404

        invalid = client.request("POST", "/#{plural}", headers: json, body: #{invalid_body.inspect})
        check "invalid input status", invalid.status, 422
        check "invalid input field", JSON.parse(invalid.body)["fields"].key?(#{invalid_key.inspect}), true

        unknown = client.request("POST", "/#{plural}", headers: json, body: #{JSON.generate(unknown_hash).inspect})
        check "unknown field status", unknown.status, 422
        check "unknown field error", JSON.parse(unknown.body)["fields"]["unexpected_field"], "is not permitted"

        updated = client.request("PATCH", "/#{plural}/1", headers: json, body: #{JSON.generate(update_hash).inspect})
        check "update", updated.status, 200
        check "update body", JSON.parse(updated.body), #{expected_updated.inspect}

        after_update = client.get("/#{plural}/1")
        check "show after update", JSON.parse(after_update.body), #{expected_updated.inspect}

        deleted = client.request("DELETE", "/#{plural}/1")
        check "delete", deleted.status, 204

        gone = client.get("/#{plural}/1")
        check "missing after delete", gone.status, 404

        missing_delete = client.request("DELETE", "/#{plural}/999")
        check "delete missing", missing_delete.status, 404

        puts $failures == 0 ? "all checks pass" : "\#{$failures} checks failed"
        exit($failures == 0 ? 0 : 1)
      RUBY
    end

    def self.render_html_test(model_class, plural, app_info, fields)
      app_module = app_info[:app_module]
      app_class = app_info[:app_class]
      db_env = app_info[:db_env]

      text_field = fields.find { |f| f.type == :string || f.type == :text }
      create_pairs = {}
      fields.each do |f|
        create_pairs[f.name] = f == text_field ? "<script>alert(1)</script>" : f.sample_form_create
      end
      update_pairs = {}
      fields.each { |f| update_pairs[f.name] = f.sample_form_update }
      first = fields.first
      invalid_target = fields.find { |f| !f.null? || f.type != :text }
      invalid_check = if invalid_target
                        bad_val = invalid_target.null? && invalid_target.type == :string ? ("a" * 256) : invalid_target.sample_invalid_form
                        invalid_pairs = create_pairs.merge(invalid_target.name => bad_val)
                        <<~RUBY
                          invalid = client.request("POST", "/#{plural}", headers: authed, body: encode_form(#{invalid_pairs.inspect}.merge("_csrf" => csrf)))
                          check "invalid input status", invalid.status, 422
                        RUBY
                      else
                        ""
                      end
      unknown_pairs = create_pairs.merge("unexpected_field" => "nope")
      updated_snippet = first.type == :json ? "false" : first.sample_update.to_s

      escape_checks = if text_field
                        <<~RUBY
                          check "show escapes HTML", shown.body.include?("&lt;script&gt;alert(1)&lt;/script&gt;") && !shown.body.include?("<script>"), true
                          check "index escapes HTML", listed.body.include?("&lt;script&gt;alert(1)&lt;/script&gt;") && !listed.body.include?("<script>"), true
                        RUBY
                      else
                        ""
                      end

      <<~RUBY
        # #{model_class} HTML CRUD test: runs on CRuby and as a native binary via bin/check.
        require_relative "../app"
        require "road/testing"

        $failures = 0

        def check(label, actual, expected)
          ok = actual == expected
          $failures += 1 unless ok
          puts "\#{ok ? "ok  " : "FAIL"} \#{label}: \#{actual}\#{ok ? "" : " (expected \#{expected})"}"
        end

        def encode_form(pairs)
          pairs.map { |k, v| "\#{Road.query_component(k)}=\#{Road.query_component(v)}" }.join("&")
        end

        path = ENV.fetch(#{db_env.inspect}, "build/#{plural}_test.sqlite3")
        Dir.mkdir("build") if path.start_with?("build/") && !Dir.exist?("build")
        [path, "\#{path}-wal", "\#{path}-shm"].each { |f| File.delete(f) if File.exist?(f) }
        #{app_module}.path = path
        latest = Spinoff.migrations.map { |m| m.version }.max
        check "migrate to the latest version", #{app_module}.migrate, latest
        check "every migration file is in db/migrations.rb", Spinoff::Migrator.missing("db/migrations").length, 0
        check "models match schema", Spinoff::Model.problems, []

        client = Road::Testing::Client.new(#{app_class})
        form_type = "application/x-www-form-urlencoded"

        no_csrf = client.request("POST", "/#{plural}", headers: {"Content-Type" => form_type}, body: encode_form(#{create_pairs.inspect}))
        check "create without CSRF rejected", no_csrf.status, 403

        new_page = client.get("/#{plural}/new")
        check "new form", new_page.status, 200
        cookie = new_page.header("set-cookie").split(";", 2).first
        csrf = new_page.body[/name="_csrf" value="([^"]+)"/, 1]
        check "csrf token rendered", !csrf.nil? && !csrf.empty?, true
        authed = {"Content-Type" => form_type, "Cookie" => cookie}

        bad_csrf = client.request("POST", "/#{plural}", headers: authed, body: encode_form(#{create_pairs.inspect}.merge("_csrf" => "wrong")))
        check "create with wrong CSRF rejected", bad_csrf.status, 403

        created = client.request("POST", "/#{plural}", headers: authed, body: encode_form(#{create_pairs.inspect}.merge("_csrf" => csrf)))
        check "create redirects", created.status, 303
        check "create location", created.header("location"), "/#{plural}/1"

        shown = client.get("/#{plural}/1")
        check "show", shown.status, 200
        listed = client.get("/#{plural}")
        check "index", listed.status, 200
        #{escape_checks.rstrip}
        missing = client.get("/#{plural}/999")
        check "missing id", missing.status, 404

        #{invalid_check.rstrip}

        unknown = client.request("POST", "/#{plural}", headers: authed, body: encode_form(#{unknown_pairs.inspect}.merge("_csrf" => csrf)))
        check "unknown field status", unknown.status, 422

        edit_page = client.get("/#{plural}/1/edit")
        check "edit form", edit_page.status, 200

        updated = client.request("POST", "/#{plural}/1", headers: authed, body: encode_form(#{update_pairs.inspect}.merge("_csrf" => csrf)))
        check "update redirects", updated.status, 303
        after_update = client.get("/#{plural}/1")
        check "show after update", after_update.body.include?(#{updated_snippet.inspect}), true

        delete_no_csrf = client.request("POST", "/#{plural}/1/delete", headers: {"Content-Type" => form_type})
        check "delete without CSRF rejected", delete_no_csrf.status, 403

        deleted = client.request("POST", "/#{plural}/1/delete", headers: authed, body: encode_form({"_csrf" => csrf}))
        check "delete redirects", deleted.status, 303

        gone = client.get("/#{plural}/1")
        check "missing after delete", gone.status, 404

        puts $failures == 0 ? "all checks pass" : "\#{$failures} checks failed"
        exit($failures == 0 ? 0 : 1)
      RUBY
    end
  end
end
