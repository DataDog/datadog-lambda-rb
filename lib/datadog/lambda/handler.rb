# frozen_string_literal: true

#
# Unless explicitly stated otherwise all files in this repository are licensed
# under the Apache License Version 2.0.
#
# This product includes software developed at Datadog (https://www.datadoghq.com/).
# Copyright 2026 Datadog, Inc.
#

module Datadog
  module Lambda
    # Lambda handler that runs the handler named in DD_LAMBDA_HANDLER inside
    # Datadog::Lambda.wrap, so functions are traced without code changes.
    #
    # Set the function handler to
    # `datadog/lambda/handler.Datadog::Lambda::Handler.handle`.
    #
    # The layer also ships this file in /opt/ruby/lib, which is on the Ruby
    # runtime's load path, so loading it activates no gems. Keep it free of
    # top-level requires.
    module Handler
      class << self
        def handle(event:, context:)
          return call_handler(event, context) unless @traced

          Datadog::Lambda.wrap(event, context) { call_handler(event, context) }
        end

        # Loads Datadog and the handler. A missing or malformed handler, or an
        # error while loading the handler file, raises so the runtime reports
        # an init error.
        #
        # Datadog loads before the handler file so its gems are active before
        # the handler runs `require 'bundler/setup'`, and is configured after
        # it so integrations can patch the gems the handler loaded.
        def load_handler(handler)
          @file, @class_name, @method_name = parse(handler)
          loaded = load_datadog unless bundle_conflict?
          require @file
          loaded = load_datadog if loaded.nil?
          @traced = loaded && configure_datadog
        end

        private

        # Matches how the Lambda Ruby runtime calls `_HANDLER`.
        def call_handler(event, context)
          receiver = @class_name ? Kernel.const_get(@class_name) : TOPLEVEL_BINDING.receiver
          receiver.__send__(@method_name, event:, context:)
        end

        def parse(handler)
          parts = handler.to_s.split('.')
          return [parts[0], nil, parts[1]] if parts.size == 2
          return parts if parts.size == 3

          raise ArgumentError, "Invalid DD_LAMBDA_HANDLER #{handler.inspect}, must be of form " \
                               'FILENAME.METHOD or FILENAME.CLASS.METHOD'
        end

        def load_datadog
          require 'datadog/lambda'
          load_libddwaf
          true
        rescue StandardError, ScriptError => e
          warn "datadog-lambda: running handler without Datadog: #{e.class}: #{e.message}"
          false
        end

        # AppSec requires libddwaf while configuring, which runs after the
        # handler file may have hidden gems outside its bundle with
        # `require 'bundler/setup'`.
        def load_libddwaf
          return unless %w[true 1].include?(ENV['DD_APPSEC_ENABLED'].to_s.strip.downcase)

          require 'libddwaf'
        rescue LoadError
          # AppSec logs the error and disables itself when it configures.
        end

        def configure_datadog
          unless defined?(Datadog::Lambda::REENTRANT)
            warn "datadog-lambda: datadog-lambda #{Datadog::Lambda::VERSION::STRING} can't wrap a handler that " \
                 'may wrap itself, running handler without wrapping it'
            return false
          end

          Datadog::Lambda.configure_apm
          true
        rescue StandardError, ScriptError => e
          warn "datadog-lambda: running handler without Datadog: #{e.class}: #{e.message}"
          false
        end

        # Loading Datadog activates its gems and some default gems. If the
        # function's lockfile pins a different version of any of them,
        # `require 'bundler/setup'` in the handler would then raise
        # Gem::LoadError. In that case, load the handler first so Datadog loads
        # from the bundle, if it is there.
        def bundle_conflict?
          locked = locked_gems
          return false unless locked.any? && datadog_gems.any? { |name, version| locked[name]&.none?(version) }

          warn "datadog-lambda: #{lockfile} pins other versions of Datadog's gems, loading Datadog after the handler"
          true
        rescue StandardError, ScriptError => e
          warn "datadog-lambda: loading Datadog after the handler: #{e.class}: #{e.message}"
          true
        end

        # Matches how Bundler finds the lockfile.
        def lockfile
          gemfile = ENV['BUNDLE_GEMFILE'] || (File.exist?('gems.rb') ? 'gems.rb' : 'Gemfile')
          gemfile.end_with?('gems.rb') ? gemfile.sub(/rb\z/, 'locked') : "#{gemfile}.lock"
        end

        # Maps each gem in the lockfile to its versions, without platforms.
        def locked_gems
          return {} unless File.exist?(lockfile)

          specs = File.read(lockfile).scan(/^ {4}(\S+) \(([^-)]+)/)
          specs.group_by(&:first).transform_values { |pairs| pairs.map(&:last) }
        end

        # Maps each gem that loading Datadog may activate to the version
        # RubyGems picks. Datadog requires default gems like `ipaddr` and `erb`
        # without declaring them, so this includes every default gem.
        def datadog_gems(deps = datadog_dependencies, found = {})
          deps.each do |dep|
            next if found.key?(dep.name)

            spec = dep.to_spec
            found[dep.name] = spec.version.to_s
            datadog_gems(spec.runtime_dependencies, found)
          end
          found
        end

        def datadog_dependencies
          names = %w[datadog-lambda datadog] + Gem::Specification.stubs.select(&:default_gem?).map(&:name)
          names.map { |name| Gem::Dependency.new(name) }
        end
      end
    end
  end
end

Datadog::Lambda::Handler.load_handler(ENV['DD_LAMBDA_HANDLER'])
