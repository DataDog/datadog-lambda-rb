# frozen_string_literal: true

# rubocop:disable Metrics/BlockLength
require 'datadog/lambda'
require 'fileutils'
require 'tmpdir'
require_relative '../lambdacontext'

describe 'Datadog::Lambda::Handler' do
  let(:handler_file) { File.expand_path('../../../lib/datadog/lambda/handler.rb', __dir__) }
  let(:ctx) { LambdaContext.new }

  # Runs each example in a fresh task root on the load path, like /var/task.
  around do |example|
    Dir.mktmpdir do |dir|
      @task_root = dir
      $LOAD_PATH.unshift(dir)
      Dir.chdir(dir) { example.run }
    ensure
      $LOAD_PATH.delete(dir)
    end
  end

  before do
    $handler_spec_order = []
    allow(Datadog::Lambda).to receive(:configure_apm) { $handler_spec_order << :datadog }
  end

  def write(path, code)
    path = File.join(@task_root, path)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, code)
  end

  def load_handler(dd_lambda_handler)
    stub_const('ENV', ENV.to_h.except('BUNDLE_GEMFILE').merge('DD_LAMBDA_HANDLER' => dd_lambda_handler))
    load handler_file
    Datadog::Lambda::Handler
  end

  def invoke(event = { 'a' => 1 })
    Datadog::Lambda::Handler.handle(event: event, context: ctx)
  end

  context 'with a customer handler.rb that defines a top-level handler method' do
    before do
      write 'handler.rb', <<~RUBY
        def handler(event:, context:)
          { event: event, span: Datadog::Tracing.active_span&.name }
        end
      RUBY
      load_handler('handler.handler')
    end

    it 'runs the customer handler inside an aws.lambda span' do
      expect(invoke).to eq(event: { 'a' => 1 }, span: 'aws.lambda')
    end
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

  it 'runs the customer handler without Datadog when Datadog setup fails' do
    allow(Datadog::Lambda).to receive(:configure_apm).and_raise('setup failed')
    write 'untraced_fn.rb', <<~RUBY
      def handler_spec_untraced(event:, context:)
        Datadog::Tracing.active_span&.name || 'untraced'
      end
    RUBY

    expect { load_handler('untraced_fn.handler_spec_untraced') }
      .to output(/running handler without Datadog: RuntimeError: setup failed/).to_stderr
    expect(invoke).to eq('untraced')
  end

  describe 'load order with Bundler' do
    def write_order_handler(name)
      write "#{name}.rb", <<~RUBY
        $handler_spec_order << :handler
        def #{name}(event:, context:); end
      RUBY
    end

    def lock(name, version)
      "GEM\n  remote: https://rubygems.org/\n  specs:\n    #{name} (#{version})\n"
    end

    let(:statsd_version) { Gem.loaded_specs['dogstatsd-ruby'].version.to_s }

    it 'loads Datadog first without a lockfile' do
      write_order_handler('order_no_lock')
      load_handler('order_no_lock.order_no_lock')

      expect($handler_spec_order).to eq(%i[datadog handler])
    end

    it 'loads Datadog first when the lockfile pins the same versions' do
      write 'Gemfile.lock', lock('dogstatsd-ruby', statsd_version)
      write_order_handler('order_same_lock')
      load_handler('order_same_lock.order_same_lock')

      expect($handler_spec_order).to eq(%i[datadog handler])
    end

    { 'Gemfile' => 'Gemfile.lock', 'gems.rb' => 'gems.locked' }.each do |gemfile, lockfile|
      it "loads the handler first when #{lockfile} pins another version of a Datadog gem" do
        write gemfile, ''
        write lockfile, lock('dogstatsd-ruby', '0.0.1')
        write_order_handler("order_#{gemfile.tr('.', '_')}")

        expect { load_handler("order_#{gemfile.tr('.', '_')}.order_#{gemfile.tr('.', '_')}") }
          .to output(/#{lockfile} pins other versions of Datadog's gems/).to_stderr
        expect($handler_spec_order).to eq(%i[handler datadog])
      end
    end
  end
end
# rubocop:enable Metrics/BlockLength
