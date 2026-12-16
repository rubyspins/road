# frozen_string_literal: true

# Foreground development server with file-change reload on CRuby (`road server`),
# exposing its lifecycle cleanly for `road spin-up`. Keeps dependency installation
# and migrations outside `road server`, reports the listening URL only after TCP
# readiness, keeps the last working version running on a syntax error, and cleans up
# its child process group on SIGINT/SIGTERM. CRuby only.
require "rbconfig"
require "socket"
require "stringio"
require_relative "views_command"
require_relative "i18n_command"

class Road
  class DevServer
    SKIP_DIRS = %w[.git build tmp vendor node_modules .bundle].freeze
    WATCH_EXTS = %w[.rb .erb .json].freeze
    READY_TIMEOUT = 10.0
    STOP_TIMEOUT = 3.0

    def self.help(program = "road server")
      <<~TEXT
        #{program} [ENTRY] [--port PORT] [--bind HOST] [--no-reload] [--poll SECONDS]
          Starts an already prepared Road app in the foreground on CRuby (default ENTRY:
          server.rb, else config.ru). Reports the listening URL only after the server accepts
          connections. Restarts on .rb/.erb/.json changes unless --no-reload is given, and
          keeps the previous working server running when an edited Ruby file has a syntax
          error. Does not install gems or run migrations.
      TEXT
    end

    def self.run_cli(argv, program = "road server", out = $stdout, err = $stderr, dir: Dir.pwd)
      host = ENV.fetch("BIND", "127.0.0.1")
      port = ENV.fetch("PORT", "4592")
      reload = true
      poll = 0.3
      positional = []
      args = argv.dup
      until args.empty?
        arg = args.shift
        case arg
        when "-h", "--help"
          out.print help(program)
          return 0
        when "--no-reload" then reload = false
        when "-p", "--port"
          port = args.shift
          return usage(program, err, "--port needs a port number") if port.nil?
        when /\A--port=(.*)\z/ then port = Regexp.last_match(1)
        when "-b", "--bind"
          host = args.shift
          return usage(program, err, "--bind needs a host address") if host.nil?
        when /\A--bind=(.*)\z/ then host = Regexp.last_match(1)
        when "--poll"
          poll_str = args.shift
          return usage(program, err, "--poll needs seconds") if poll_str.nil?
          poll = parse_poll(poll_str)
          return usage(program, err, "invalid --poll #{poll_str.inspect}") if poll.nil?
        when /\A--poll=(.*)\z/
          poll = parse_poll(Regexp.last_match(1))
          return usage(program, err, "invalid --poll #{Regexp.last_match(1).inspect}") if poll.nil?
        when /\A-/ then return usage(program, err, "unknown option #{arg}")
        else positional << arg
        end
      end
      return usage(program, err, "expected at most one ENTRY path") if positional.length > 1
      unless port.to_s.match?(/\A\d+\z/) && (0..65535).cover?(port.to_i)
        return usage(program, err, "invalid --port #{port.inspect} (expected 0..65535)")
      end
      begin
        server = new(dir: dir, entry: positional.first, host: host, port: port.to_i,
                     reload: reload, poll: poll, out: out, err: err, program: program)
      rescue ArgumentError => e
        err.puts "#{program}: #{e.message}"
        return 1
      end
      server.run
    end

    def self.parse_poll(str)
      return nil unless str.match?(/\A\d+(?:\.\d+)?\z/)
      val = str.to_f
      val > 0.0 && val <= 60.0 ? val : nil
    end

    def self.usage(program, err, message)
      err.puts "#{program}: #{message}"
      err.print help(program)
      2
    end

    attr_reader :dir, :entry, :host, :port, :url

    def initialize(dir: Dir.pwd, entry: nil, host: "127.0.0.1", port: 4592, reload: true,
                   poll: 0.3, out: $stdout, err: $stderr, program: "road server",
                   on_ready: nil, on_change: nil)
      @dir = File.expand_path(dir)
      @entry = resolve_entry(entry)
      @host = host
      @port = port == 0 ? pick_port(host) : port
      @url = "http://#{@host}:#{@port}"
      @reload = reload
      @poll = poll
      @out = out
      @err = err
      @program = program
      @on_ready = on_ready
      @on_change = on_change
      @child_pid = nil
      @stopping = false
      @snapshot = {}
    end

    # Runs the server in the foreground until SIGINT/SIGTERM (returns 0) or fatal boot error (1).
    def run
      prev_int = Signal.trap("INT") { @stopping = true }
      prev_term = Signal.trap("TERM") { @stopping = true }
      @snapshot = take_snapshot if @reload

      unless start_checked(initial: true)
        return 1
      end

      until @stopping
        sleep_step(@poll)
        break if @stopping

        if @child_pid && reaped?(@child_pid)
          @child_pid = nil
          unless @reload
            @err.puts "#{@program}: server exited"
            return 1
          end
          @err.puts "#{@program}: server exited (waiting for changes)"
        end

        next unless @reload
        current = take_snapshot
        changed = diff_snapshots(@snapshot, current)
        next if changed.empty?
        @snapshot = current
        @on_change&.call(changed)

        rb_changed = changed.select { |rel| rel.end_with?(".rb") && File.file?(File.join(@dir, rel)) }
        bad = first_syntax_error(rb_changed)
        if bad
          @err.puts "#{@program}: syntax error in #{bad[0]}: #{bad[1]} (keeping previous server running)"
          @err.flush
          next
        end

        err_msg = recompile_assets(changed)
        if err_msg
          @err.puts "#{@program}: #{err_msg} (keeping previous server running)"
          @err.flush
          next
        end

        @out.puts "#{@program}: reloading (#{changed.join(", ")})"
        @out.flush
        stop_child
        start_checked(initial: false)
      end
      0
    ensure
      stop_child
      Signal.trap("INT", prev_int) if prev_int
      Signal.trap("TERM", prev_term) if prev_term
    end

    def stop
      @stopping = true
      stop_child
    end

    def child_alive?
      return false if @child_pid.nil?
      !reaped?(@child_pid)
    end

    private

    def resolve_entry(entry)
      if entry
        full = File.expand_path(entry, @dir)
        raise ArgumentError, "no such entry file #{entry}" unless File.file?(full)
        return entry
      end
      return "server.rb" if File.file?(File.join(@dir, "server.rb"))
      return "config.ru" if File.file?(File.join(@dir, "config.ru"))
      raise ArgumentError, "no server.rb or config.ru in #{@dir} (pass ENTRY)"
    end

    def pick_port(host)
      TCPServer.open(host, 0) { |s| s.addr[1] }
    end

    def start_checked(initial:)
      if initial
        rb_files = take_snapshot.keys.select { |rel| rel.end_with?(".rb") }
        bad = first_syntax_error(rb_files)
        if bad
          @err.puts "#{@program}: syntax error in #{bad[0]}: #{bad[1]}"
          @err.flush
          return false
        end
        unless port_free?
          @err.puts "#{@program}: port #{@port} on #{@host} is already in use"
          @err.flush
          return false
        end
      end
      spawn_child
      unless wait_ready
        stop_child
        unless @stopping
          @err.puts "#{@program}: server did not become ready on #{@url}"
          @err.flush
        end
        return false
      end
      @out.puts "listening on #{@url}"
      @out.flush
      @on_ready&.call(@url)
      true
    end

    def port_free?
      s = TCPServer.new(@host, @port)
      s.close
      true
    rescue Errno::EADDRINUSE
      false
    rescue SystemCallError
      true
    end

    def spawn_child
      cmd = child_command
      # The app's own output (request logs, puts) shows in the terminal; a StringIO has no descriptor.
      out = @out.respond_to?(:fileno) && @out.fileno ? @out : File::NULL
      err = @err.respond_to?(:fileno) && @err.fileno ? @err : File::NULL
      gemfile = File.join(@dir, "Gemfile")
      if File.file?(gemfile)
        env = DevServer.project_bundle_env(@dir)
        env["BIND"] = @host
        env["PORT"] = @port.to_s
        env["WORKERS"] = "1"
        @child_pid = Process.spawn(env, *cmd, chdir: @dir, out: out, err: err, pgroup: true, unsetenv_others: true)
      else
        env = {"BIND" => @host, "PORT" => @port.to_s, "WORKERS" => "1"}
        @child_pid = Process.spawn(env, *cmd, chdir: @dir, out: out, err: err, pgroup: true)
      end
    end

    BUNDLER_KEY = ->(k) { k.start_with?("BUNDLE_", "BUNDLER_") || k == "RUBYOPT" || k == "RUBYLIB" }

    # The environment for a child that runs under dir's own bundle: the current ENV with the
    # variables Bundler set for this process undone (Bundler.unbundled_env). Other
    # variables follow ENV, so one removed from ENV stays removed.
    def self.project_bundle_env(dir, env = ENV)
      merged = env.to_h.reject { |k, _| BUNDLER_KEY.call(k) }
      if defined?(Bundler)
        Bundler.unbundled_env.each { |k, v| merged[k] = v if BUNDLER_KEY.call(k) }
      end
      # Keep an explicit BUNDLE_APP_CONFIG only when it belongs to this project.
      app_cfg = env["BUNDLE_APP_CONFIG"]
      if app_cfg && !app_cfg.empty? && safe_realpath(File.dirname(app_cfg)).start_with?(safe_realpath(dir))
        merged["BUNDLE_APP_CONFIG"] = app_cfg
      end
      merged["BUNDLE_GEMFILE"] = File.join(dir, "Gemfile")
      merged
    end

    def self.safe_realpath(path)
      File.realpath(path)
    rescue SystemCallError
      File.expand_path(path)
    end

    def child_command
      if @entry.end_with?(".ru")
        base = ["puma", "-t", "1:1", "-b", "tcp://#{@host}:#{@port}", @entry]
        File.file?(File.join(@dir, "Gemfile")) ? ["bundle", "exec", *base] : base
      elsif File.file?(File.join(@dir, "Gemfile"))
        [RbConfig.ruby, "-rbundler/setup", @entry]
      else
        [RbConfig.ruby, @entry]
      end
    end

    def wait_ready
      deadline = monotonic + READY_TIMEOUT
      while monotonic < deadline && !@stopping
        return false if @child_pid.nil? || reaped?(@child_pid)
        begin
          TCPSocket.new(@host, @port).close
          return true
        rescue SystemCallError
          sleep 0.025
        end
      end
      false
    end

    def stop_child
      pid = @child_pid
      return if pid.nil?
      @child_pid = nil
      Process.kill("TERM", -pid) rescue nil
      deadline = monotonic + STOP_TIMEOUT
      until reaped?(pid) || monotonic >= deadline
        sleep 0.02
      end
      unless reaped?(pid)
        Process.kill("KILL", -pid) rescue nil
        Process.wait(pid) rescue nil
      end
    end

    def reaped?(pid)
      !Process.wait(pid, Process::WNOHANG).nil?
    rescue Errno::ECHILD
      true
    end

    def sleep_step(seconds)
      deadline = monotonic + seconds
      while !@stopping && (left = deadline - monotonic) > 0
        sleep(left < 0.05 ? left : 0.05)
      end
    end

    def monotonic = Process.clock_gettime(Process::CLOCK_MONOTONIC)

    def take_snapshot
      snap = {}
      scan_dir(@dir, "", snap)
      snap
    end

    def scan_dir(abs, rel, snap)
      Dir.children(abs).sort.each do |name|
        next if name.start_with?(".")
        child_rel = rel.empty? ? name : "#{rel}/#{name}"
        child_abs = File.join(abs, name)
        if File.directory?(child_abs)
          next if SKIP_DIRS.include?(name)
          scan_dir(child_abs, child_rel, snap)
        elsif WATCH_EXTS.any? { |ext| name.end_with?(ext) }
          stat = File.stat(child_abs) rescue next
          snap[child_rel] = [stat.mtime.to_f, stat.size]
        end
      end
    rescue SystemCallError
      nil
    end

    def diff_snapshots(before, after)
      changed = []
      after.each { |path, meta| changed << path if before[path] != meta }
      before.each_key { |path| changed << path unless after.key?(path) }
      changed.sort
    end

    def first_syntax_error(rel_paths)
      rel_paths.each do |rel|
        full = File.join(@dir, rel)
        begin
          RubyVM::InstructionSequence.compile_file(full)
        rescue SyntaxError => e
          detail = e.message.lines.first.to_s.strip
          return [rel, detail]
        end
      end
      nil
    end

    # Recompiles views.rb / locales.rb when source files change. Returns nil on success
    # or an error message string when compilation failed.
    def recompile_assets(changed)
      recompiled = false
      if changed.any? { |rel| rel.start_with?("views/") && rel.end_with?(".erb") }
        views_dir = File.join(@dir, "views")
        if File.directory?(views_dir)
          err_buf = StringIO.new
          code = Road::ViewsCommand.run([views_dir, File.join(@dir, "views.rb")], "road views", @out, err_buf)
          return err_buf.string.strip unless code == 0
          recompiled = true
        end
      end
      if changed.any? { |rel| rel.start_with?("locales/") && rel.end_with?(".json") }
        loc_dir = File.join(@dir, "locales")
        if File.directory?(loc_dir)
          err_buf = StringIO.new
          code = Road::I18nCommand.run([loc_dir, File.join(@dir, "locales.rb")], "road i18n", @out, err_buf)
          return err_buf.string.strip unless code == 0
          recompiled = true
        end
      end
      @snapshot = take_snapshot if recompiled
      nil
    end
  end
end
