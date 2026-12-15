# frozen_string_literal: true

# CLI for `road paths`: generates plain-Ruby path helper methods from an app's named
# routes, with --check for CI (mirrors road views). CRuby only.
require "shellwords"
require_relative "paths"

class Road
  module PathsCommand
    MODULE_NAME = Road::Paths::MODULE_NAME

    def self.help(program)
      <<~TEXT
        #{program} [--check] [--module NAME] [--app CLASS] ENTRY.rb [OUT.rb]
          Loads ENTRY.rb and generates plain-Ruby `def self.<name>_path(...)` helpers for
          every named route (`as: :name`) into OUT.rb (default: paths.rb) under module NAME
          (default: Paths). --check writes nothing and exits 1 when OUT.rb is missing or stale.
      TEXT
    end

    def self.run(argv, program, out = $stdout, err = $stderr)
      check = false
      module_name = "Paths"
      app_name = nil
      positional = []
      args = argv.dup
      until args.empty?
        arg = args.shift
        case arg
        when "-h", "--help"
          out.print help(program)
          return 0
        when "--check" then check = true
        when "--module"
          module_name = args.shift
          return usage(program, err, "--module needs a module name") if module_name.nil?
        when /\A--module=(.*)\z/ then module_name = Regexp.last_match(1)
        when "--app"
          app_name = args.shift
          return usage(program, err, "--app needs a Road class name") if app_name.nil?
        when /\A--app=(.*)\z/ then app_name = Regexp.last_match(1)
        when /\A-/ then return usage(program, err, "unknown option #{arg}")
        else positional << arg
        end
      end
      return usage(program, err, "expected ENTRY.rb [OUT.rb]") if positional.empty? || positional.length > 2
      unless MODULE_NAME.match?(module_name)
        return usage(program, err, "--module takes a constant name such as Paths (got #{module_name.inspect})")
      end
      entry = positional[0]
      target = positional[1] || "paths.rb"
      return refuse(err, program, "no such file #{entry}") unless File.file?(entry)

      begin
        app_class = load_app(entry, app_name)
        source = Road::Paths.generate(app_class.router, module_name)
      rescue StandardError, LoadError, SyntaxError => e
        return refuse(err, program, e.message)
      end

      again = rerun(program, module_name, app_name, positional)
      check ? check_file(target, source, again, out, err, program) : write_file(entry, target, source, out, err, program)
    end

    def self.load_app(entry, app_name)
      before = Road.subclasses
      load File.expand_path(entry)
      if app_name
        klass = Object.const_get(app_name)
        raise ArgumentError, "#{app_name} is not a Road subclass" unless klass.is_a?(Class) && klass < Road
        return klass
      end
      added = Road.subclasses - before
      candidates = (added.empty? ? Road.subclasses : added).select { |c| c.router.table.any? { |r| !r.name.nil? } }
      raise ArgumentError, "no Road app with named routes found in #{entry}" if candidates.empty?
      if candidates.length > 1
        names = candidates.map(&:name).join(", ")
        raise ArgumentError, "multiple Road apps with named routes (#{names}): pass --app CLASS"
      end
      candidates.first
    end

    def self.check_file(target, source, again, out, err, program)
      return refuse(err, program, "#{target} does not exist: run #{again}") unless File.file?(target)
      current = File.binread(target).force_encoding("UTF-8")
      return refuse(err, program, "#{target} is stale: run #{again}") unless current.valid_encoding? && current == source
      out.puts "#{target} is current"
      0
    rescue SystemCallError => e
      refuse(err, program, "cannot check #{target}: #{e.message}")
    end

    def self.write_file(entry, target, source, out, err, program)
      parent = File.dirname(target)
      return refuse(err, program, "no directory #{parent} for #{target}") unless File.directory?(parent)
      staged = File.join(parent, ".#{File.basename(target)}.#{Process.pid}.tmp")
      created = false
      begin
        File.open(staged, "wbx") do |file|
          created = true
          file.write(source)
        end
        File.rename(staged, target)
      rescue SystemCallError => e
        return refuse(err, program, "cannot write #{target}: #{e.message}")
      ensure
        File.delete(staged) if created && File.exist?(staged)
      end
      out.puts "#{entry} -> #{target}"
      0
    end

    def self.rerun(program, module_name, app_name, positional)
      parts = [program]
      parts += ["--module", module_name] unless module_name == "Paths"
      parts += ["--app", app_name] if app_name
      parts += positional.map { |p| Shellwords.escape(p) }
      parts.join(" ")
    end

    def self.usage(program, err, message)
      err.puts "#{program}: #{message}"
      err.print help(program)
      2
    end

    def self.refuse(err, program, message)
      err.puts "#{program}: #{message}"
      1
    end
  end
end
