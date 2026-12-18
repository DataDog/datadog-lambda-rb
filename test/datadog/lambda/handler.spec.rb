# frozen_string_literal: true

# rubocop:disable Metrics/BlockLength
require 'datadog/lambda'
require 'fileutils'
require 'json'
require 'open3'
require 'tmpdir'
require_relative '../lambdacontext'

describe 'Datadog::Lambda::Handler' do
  let(:handler_file) { File.expand_path('../../../lib/datadog/lambda/handler.rb', __dir__) }
  let(:ctx) { LambdaContext.new }

  # Runs each example in a fresh task root, like /var/task.
  around do |example|
    Dir.mktmpdir do |dir|
      @task_root = dir
      example.run
    end
  end

  def write(path, code)
    path = File.join(@task_root, path)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, code)
  end

  context 'in the test process' do
    around do |example|
      $LOAD_PATH.unshift(@task_root)
      Dir.chdir(@task_root) { example.run }
    ensure
      $LOAD_PATH.delete(@task_root)
    end

    # Datadog is already loaded here; configuring it again would change the
    # tracer for the rest of the suite.
    before { allow(Datadog::Lambda).to receive(:configure_apm) }

    def load_handler(dd_lambda_handler)
      stub_const('ENV', ENV.to_h.except('BUNDLE_GEMFILE').merge('DD_LAMBDA_HANDLER' => dd_lambda_handler))
      load handler_file
    end

    def invoke(event = { 'a' => 1 })
      Datadog::Lambda::Handler.handle(event: event, context: ctx)
    end

    it 'runs a customer handler.rb with a top-level handler method inside an aws.lambda span' do
      write 'handler.rb', <<~RUBY
        def handler(event:, context:)
          { event: event, span: Datadog::Tracing.active_span&.name }
        end
      RUBY
      load_handler('handler.handler')

      expect(invoke).to eq(event: { 'a' => 1 }, span: 'aws.lambda')
    end

    it 'runs a FILE.CLASS.METHOD handler' do
      write 'class_fn.rb', <<~RUBY
        module HandlerSpec
          class Fn
            def self.call(event:, context:)
              "class #{'#{event}'}"
            end
          end
        end
      RUBY
      load_handler('class_fn.HandlerSpec::Fn.call')

      expect(invoke('e')).to eq('class e')
    end

    it 'runs a DIR/FILE.METHOD handler' do
      write 'nested/dir_fn.rb', <<~RUBY
        def handler_spec_dir_fn(event:, context:)
          'dir'
        end
      RUBY
      load_handler('nested/dir_fn.handler_spec_dir_fn')

      expect(invoke).to eq('dir')
    end

    it 'passes customer exceptions through' do
      write 'raise_fn.rb', <<~RUBY
        class HandlerSpecError < StandardError; end
        def handler_spec_raise(event:, context:)
          raise HandlerSpecError, 'customer error'
        end
      RUBY
      load_handler('raise_fn.handler_spec_raise')

      expect { invoke }.to raise_error(HandlerSpecError, 'customer error')
    end

    it 'only traces once when the customer handler also wraps itself' do
      write 'wrapped_fn.rb', <<~RUBY
        def handler_spec_wrapped(event:, context:)
          Datadog::Lambda.wrap(event, context) do
            span = Datadog::Tracing.active_span
            [span.name, span.parent_id]
          end
        end
      RUBY
      load_handler('wrapped_fn.handler_spec_wrapped')

      expect(invoke).to eq(['aws.lambda', 0])
    end

    [nil, '', 'handler', 'a.b.c.d'].each do |value|
      it "raises an init error for DD_LAMBDA_HANDLER=#{value.inspect}" do
        expect { load_handler(value) }.to raise_error(ArgumentError, /Invalid DD_LAMBDA_HANDLER/)
      end
    end

    it 'raises an init error when the handler file does not exist' do
      expect { load_handler('missing_fn.handler') }.to raise_error(LoadError, /missing_fn/)
    end

    it 'raises an init error when the handler file has a syntax error' do
      write 'syntax_fn.rb', 'def handler_spec_syntax(event:, context:'
      expect { load_handler('syntax_fn.handler_spec_syntax') }.to raise_error(SyntaxError)
    end

    context 'when the handler runs without Datadog' do
      before do
        write 'untraced_fn.rb', <<~RUBY
          def handler_spec_untraced(event:, context:)
            Datadog::Tracing.active_span&.name || 'untraced'
          end
        RUBY
      end

      it 'runs it unwrapped when Datadog setup fails' do
        allow(Datadog::Lambda).to receive(:configure_apm).and_raise('setup failed')

        expect { load_handler('untraced_fn.handler_spec_untraced') }
          .to output(/running handler without Datadog: RuntimeError: setup failed/).to_stderr
        expect(invoke).to eq('untraced')
      end

      it 'runs it unwrapped when the loaded datadog-lambda can wrap a handler twice' do
        hide_const('Datadog::Lambda::REENTRANT')

        expect { load_handler('untraced_fn.handler_spec_untraced') }
          .to output(/can't wrap a handler that may wrap itself/).to_stderr
        expect(invoke).to eq('untraced')
      end
    end
  end

  # Runs the handler in a new Ruby process without Bundler, like the Lambda
  # runtime: datadog-lambda is an installed gem and the handler file is on the
  # load path, as in the layer's /opt/ruby/lib.
  context 'in a Lambda-like process' do
    repo = File.expand_path('../../..', __dir__)

    before(:context) do
      @layer = Dir.mktmpdir
      spec = Gem::Specification.load(File.join(repo, 'datadog-lambda.gemspec'))
      FileUtils.mkdir_p(%W[#{@layer}/gems #{@layer}/specifications #{@layer}/lib/datadog/lambda])
      File.symlink(repo, "#{@layer}/gems/#{spec.full_name}")
      File.write("#{@layer}/specifications/#{spec.full_name}.gemspec", spec.to_ruby)
      FileUtils.cp(File.join(repo, 'lib/datadog/lambda/handler.rb'), "#{@layer}/lib/datadog/lambda/")
    end

    after(:context) { FileUtils.rm_rf(@layer) }

    def run_handler(dd_lambda_handler, env = {})
      script = <<~RUBY
        $LOAD_PATH.unshift(Dir.pwd)
        require 'datadog/lambda/handler'
        require 'json'
        ctx = Struct.new(:function_name, :function_version, :invoked_function_arn, :memory_limit_in_mb, :aws_request_id)
                    .new('fn', '$LATEST', 'arn:aws:lambda:us-east-1:123456789012:function:fn', 128, 'request')
        puts "RESULT:\#{Datadog::Lambda::Handler.handle(event: {}, context: ctx).to_json}"
      RUBY
      env = env.merge(
        'DD_LAMBDA_HANDLER' => dd_lambda_handler,
        'GEM_PATH' => [@layer, Bundler.bundle_path.to_s, *Gem.path].uniq.join(File::PATH_SEPARATOR)
      )
      out, err, status = Bundler.with_unbundled_env do
        Open3.capture3(env, RbConfig.ruby, '-I', "#{@layer}/lib", '-e', script, chdir: @task_root)
      end
      raise "handler process failed: #{err}" unless status.success?

      result = JSON.parse(out[/^RESULT:(.*)$/, 1])
      spans = out.scan(/^\{"traces".*$/).flat_map { |line| JSON.parse(line)['traces'].flatten }
      [result, spans.map { |span| span['name'] }, err]
    end

    it 'traces AWS SDK calls from gems the handler file loads' do
      write 'aws_fn.rb', <<~RUBY
        require 'aws-sdk-core'
        def handler(event:, context:)
          Aws::STS::Client.new(region: 'us-east-1', stub_responses: true).get_caller_identity
          'ok'
        end
      RUBY

      result, spans, = run_handler('aws_fn.handler')

      expect(result).to eq('ok')
      expect(spans).to contain_exactly('aws.command', 'aws.lambda')
    end

    it 'keeps tags that the handler file sets with Datadog.configure' do
      write 'tags_fn.rb', <<~RUBY
        require 'datadog'
        Datadog.configure { |c| c.tags = { 'team' => 'serverless' } }
        def handler(event:, context:)
          Datadog.configuration.tags
        end
      RUBY

      result, = run_handler('tags_fn.handler')

      expect(result).to include('team' => 'serverless', '_dd.origin' => 'lambda')
    end

    describe 'with Bundler' do
      # Bundler.setup raises Gem::LoadError if Datadog already activated a
      # gem the lockfile pins at another version, so the handler file must
      # see whether Datadog loaded first.
      before do
        write 'order_fn.rb', <<~RUBY
          DATADOG_LOADED_FIRST = !defined?(Datadog::Lambda::VERSION).nil?
          def handler(event:, context:)
            DATADOG_LOADED_FIRST
          end
        RUBY
      end

      def lock(name, version)
        "GEM\n  remote: https://rubygems.org/\n  specs:\n    #{name} (#{version})\n"
      end

      it 'keeps AppSec enabled when the handler file runs bundler/setup without Datadog in its Gemfile' do
        write 'Gemfile', "source 'https://rubygems.org'\n"
        write 'appsec_fn.rb', <<~RUBY
          require 'bundler/setup'
          def handler(event:, context:)
            Datadog::AppSec.enabled?
          end
        RUBY

        expect(run_handler('appsec_fn.handler', 'DD_APPSEC_ENABLED' => 'true').first).to be(true)
      end

      it 'loads Datadog first without a lockfile' do
        expect(run_handler('order_fn.handler').first).to be(true)
      end

      it 'loads Datadog first when the lockfile pins the versions Datadog uses' do
        write 'Gemfile.lock', lock('dogstatsd-ruby', Gem.loaded_specs['dogstatsd-ruby'].version)

        expect(run_handler('order_fn.handler').first).to be(true)
      end

      { 'Gemfile' => 'Gemfile.lock', 'gems.rb' => 'gems.locked' }.each do |gemfile, lockfile|
        it "loads the handler file first when #{lockfile} pins another version of a default gem" do
          write gemfile, ''
          write lockfile, lock('ipaddr', '0.0.1')

          loaded_first, _spans, err = run_handler('order_fn.handler')

          expect(loaded_first).to be(false)
          expect(err).to include("#{lockfile} pins other versions of Datadog's gems")
        end
      end

      it 'loads the handler file first when the lockfile pins another version of a Datadog dependency' do
        write 'Gemfile.lock', lock('dogstatsd-ruby', '0.0.1')

        expect(run_handler('order_fn.handler').first).to be(false)
      end
    end
  end
end
# rubocop:enable Metrics/BlockLength
