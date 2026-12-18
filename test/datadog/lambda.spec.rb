# frozen_string_literal: true

# rubocop:disable Metrics/BlockLength
require 'datadog/lambda'
require 'datadog/lambda/trace/constants'
require_relative './lambdacontext'
require_relative './lambdacontextversion'
require_relative './lambdacontextalias'

describe Datadog::Lambda do
  ctx = LambdaContext.new

  # Datadog's trace writer thread reads other variables while examples stub ENV.
  before { allow(ENV).to receive(:[]).and_call_original }
  let(:layer_tag) { RUBY_VERSION[0, 3].tr('.', '') }
  let(:default_tags) { ["dd_lambda_layer:datadog-ruby#{layer_tag}"] }

  context 'enhanced tags' do
    it 'recognizes a cold start' do
      expect(Datadog::Lambda.gen_enhanced_tags(ctx)[:cold_start]).to eq(true)
    end
  end

  describe '#wrap' do
    context 'with a handler that raises an error' do
      subject { Datadog::Lambda.wrap(event, context) { raise 'Error' } }
      let(:event) { '1' }
      let(:context) { ctx }

      it 'should raise an error if the block raises an error' do
        expect { subject }.to raise_error 'Error'
      end
    end

    context 'with a succesful handler' do
      subject { Datadog::Lambda.wrap(event, context) { { result: 100 } } }
      let(:event) { '1' }
      let(:context) { ctx }

      it 'should return the same value as returned by the block' do
        expect(subject[:result]).to be 100
      end
    end

    context 'when previous invocation successful response followed by a failing invocation' do
      before do
        # NOTE: we don't need appsec here
        allow(listener).to receive(:with_appsec) { |&block| block.call }

        Datadog::Lambda.instance_variable_set(:@listener, listener)
        Datadog::Lambda.wrap('1', ctx) { {'statusCode' => 200} }
        Datadog::Lambda.wrap('1', ctx) { raise 'boom' } rescue nil
      end

      after { Datadog::Lambda.instance_variable_set(:@listener, nil) }

      let(:listener) do
        instance_double(Datadog::Trace::Listener, on_start: nil, on_end: nil, response_override: nil)
      end

      it 'passes response of the failing invocation as nil' do
        expect(listener).to have_received(:on_end).with(response: nil, request_context: ctx)
      end
    end

    context 'when nested' do
      let(:listener) do
        instance_double(Datadog::Trace::Listener, on_start: nil, on_end: nil, response_override: nil)
      end
      let(:metrics_client) { Datadog::Lambda.instance_variable_get(:@metrics_client) }

      before do
        allow(listener).to receive(:with_appsec) { |&block| block.call }
        Datadog::Lambda.instance_variable_set(:@listener, listener)
        allow(metrics_client).to receive(:distribution)
        allow(metrics_client).to receive(:close)
      end

      after { Datadog::Lambda.instance_variable_set(:@listener, nil) }

      it 'traces and counts the invocation once and returns the inner result' do
        result = Datadog::Lambda.wrap('1', ctx) { Datadog::Lambda.wrap('1', ctx) { :inner } }

        expect(result).to eq(:inner)
        expect(listener).to have_received(:on_start).once
        expect(listener).to have_received(:on_end).once
        expect(metrics_client).to have_received(:distribution)
          .with('aws.lambda.enhanced.invocations', 1, any_args).once
        expect(metrics_client).to have_received(:close).once
      end

      it 'treats a call from a Fiber inside the invocation as nested' do
        result = Datadog::Lambda.wrap('1', ctx) { Fiber.new { Datadog::Lambda.wrap('1', ctx) { :inner } }.resume }

        expect(result).to eq(:inner)
        expect(listener).to have_received(:on_start).once
      end

      it 'traces the next invocation after a nested error' do
        expect do
          Datadog::Lambda.wrap('1', ctx) { Datadog::Lambda.wrap('1', ctx) { raise 'boom' } }
        end.to raise_error('boom')
        Datadog::Lambda.wrap('1', ctx) { :ok }

        expect(listener).to have_received(:on_start).twice
      end
    end

    context 'with a handler that sends a custom metric' do
      subject(:handler) do
        Datadog::Lambda.wrap(event, context) do
          Datadog::Lambda.metric('m1', 100, env: 'dev', region: 'nyc')
          { result: 100 }
        end
      end
      let(:event) { '1' }
      let(:context) { ctx }
      let(:metrics_client) { Datadog::Lambda.instance_variable_get(:@metrics_client) }

      it 'should print metric and close the client' do
        # Mock first distribution call which is for enhanced metrics
        expect(metrics_client).to receive(:distribution)
        # Mock second call which is our custom metric
        expect(metrics_client).to receive(:distribution).with('m1', 100, time: nil, env: 'dev', region: 'nyc')
        expect(metrics_client).to receive(:close)
        expect(handler[:result]).to be 100
      end
    end
  end

  context 'enhanced tags' do
    it 'recognizes an error as having warmed the environment' do
      expect(Datadog::Lambda.gen_enhanced_tags(ctx)[:cold_start]).to eq(false)
    end
  end

  context 'trace_context' do
    it 'should return the last trace context' do
      event = {
        'headers' => {
          'x-datadog-trace-id' => '12345',
          'x-datadog-parent-id' => '45678',
          'x-datadog-sampling-priority' => '2'
        }
      }
      Datadog::Lambda.wrap(event, ctx) do
        { result: 100 }
      end
      expect(Datadog::Lambda.trace_context).to eq(
        trace_id: '12345',
        parent_id: '45678',
        sample_mode: 2,
        source: Datadog::Trace::SOURCE_EVENT
      )
    end

    it 'correctly reads the DD_TRACE_MANAGED_SERVICES env var' do
      allow(ENV).to receive(:[]).with('DD_TRACE_MANAGED_SERVICES').and_return('true')
      expect(Datadog::Lambda.trace_managed_services?).to eq(true)
    end
    it 'correctly reads the DD_TRACE_MANAGED_SERVICES env var regardless of case' do
      allow(ENV).to receive(:[]).with('DD_TRACE_MANAGED_SERVICES').and_return('True')
      expect(Datadog::Lambda.trace_managed_services?).to eq(true)
    end
    it 'correctly reads false DD_TRACE_MANAGED_SERVICES as false' do
      allow(ENV).to receive(:[]).with('DD_TRACE_MANAGED_SERVICES').and_return('false')
      expect(Datadog::Lambda.trace_managed_services?).to eq(false)
    end
    it 'correctly reads lack of DD_TRACE_MANAGED_SERVICES as false' do
      allow(ENV).to receive(:[]).with('DD_TRACE_MANAGED_SERVICES').and_return(nil)
      expect(Datadog::Lambda.trace_managed_services?).to eq(true)
    end
  end
  context 'enhanced tags' do
    it 'makes tags from a Lambda context' do
      ctx = LambdaContext.new
      expect(Datadog::Lambda.gen_enhanced_tags(ctx)).to include(
        account_id: '172597598159',
        cold_start: false,
        functionname: "hello-dog-ruby-dev-helloRuby#{layer_tag}",
        memorysize: 128,
        region: 'us-east-1',
        resource: "hello-dog-ruby-dev-helloRuby#{layer_tag}"
      )
    end
  end
  context 'enhanced tags Version' do
    it 'makes tags from a Lambda context with $Latest' do
      ctxv = LambdaContextVersion.new
      expect(Datadog::Lambda.gen_enhanced_tags(ctxv)).to include(
        { account_id: '172597598159',
          cold_start: false,
          functionname: 'Ruby-test',
          memorysize: 128,
          region: 'us-east-1',
          resource: 'Ruby-test:1' }
      )
    end
  end
  context 'enhanced tags with an alias' do
    it 'makes tags from a Lambda context with an alias' do
      ctxa = LambdaContextAlias.new
      expect(Datadog::Lambda.gen_enhanced_tags(ctxa)).to include(
        { account_id: '172597598159',
          cold_start: false,
          functionname: 'Ruby-test',
          memorysize: 128,
          region: 'us-east-1',
          resource: 'Ruby-test:my-alias',
          executedversion: '1' }
      )
    end
  end

  describe '#metric' do
    context 'when extension is running' do
      subject(:lambda_module) { Datadog::Lambda }
      subject(:metrics_client) { lambda_module.instance_variable_get(:@metrics_client) }
      let(:statsd) { instance_double(Datadog::Statsd) }

      before(:each) do
        # Stub the extension_running? method to return true
        allow(Datadog::Utils).to receive(:extension_running?).and_return(true)

        # Mock Datadog::Statsd client
        @previous_statsd = metrics_client.instance_variable_get(:@statsd)
        metrics_client.instance_variable_set(:@statsd, statsd)
      end

      after(:each) do
        # Reset Datadog::Statsd mock
        metrics_client.instance_variable_set(:@statsd, @previous_statsd)
      end

      it 'sends metrics properly' do
        # Expect the metric method to be called with the correct arguments
        expect(lambda_module).to receive(:metric).with('metric_name', 42, env: 'dev', region: 'nyc')

        # Call the distribution method
        lambda_module.metric('metric_name', 42, env: 'dev', region: 'nyc')
      end
    end

    context 'when extension is not running' do
      it 'prints a custom metric' do
        now = Time.utc(2008, 7, 8, 9, 10)
        expect(Time).to receive(:now).and_return(now)

        output = %({"e":1215508200,"m":"m1","t":["dd_lambda_layer:datadog-ruby#{layer_tag}","t.b:v2"],"v":100})
        expect do
          Datadog::Lambda.metric('m1', 100, "t.b": 'v2')
        end.to output("#{output}\n").to_stdout
      end

      it 'prints a custom metric with a custom timestamp' do
        custom_time = Time.utc(2008, 7, 8, 9, 11)

        output = %({"e":1215508260,"m":"m1","t":["dd_lambda_layer:datadog-ruby#{layer_tag}","t.b:v2"],"v":100})
        expect do
          Datadog::Lambda.metric('m1', 100, time: custom_time, "t.b": 'v2')
        end.to output("#{output}\n").to_stdout
      end
    end
  end

  context 'enhanced metrics' do
    it 'correctly reads the DD_ENHANCED_METRICS env var' do
      allow(ENV).to receive(:[]).with('DD_ENHANCED_METRICS').and_return('true')
      expect(Datadog::Lambda.do_enhanced_metrics?).to eq(true)
    end
    it 'correctly reads the DD_ENHANCED_METRICS env var regardless of case' do
      allow(ENV).to receive(:[]).with('DD_ENHANCED_METRICS').and_return('True')
      expect(Datadog::Lambda.do_enhanced_metrics?).to eq(true)
    end
    it 'correctly reads false DD_ENHANCED_METRICS as false' do
      allow(ENV).to receive(:[]).with('DD_ENHANCED_METRICS').and_return('false')
      expect(Datadog::Lambda.do_enhanced_metrics?).to eq(false)
    end
    it 'correctly reads lack of DD_ENHANCED_METRICS as false' do
      allow(ENV).to receive(:[]).with('DD_ENHANCED_METRICS').and_return('false')
      expect(Datadog::Lambda.do_enhanced_metrics?).to eq(false)
    end
  end
  context 'enhanced metrics' do
    it 'does not submit enhanced metrics if DD_ENHANCED_METRICS is false' do
      allow(ENV).to receive(:[]).with('DD_ENHANCED_METRICS').and_return('false')
      expect(Datadog::Lambda.record_enhanced('foo', ctx)).to eq(false)
    end
    it 'submits enhanced metrics if DD_ENHANCED_METRICS is true' do
      allow(ENV).to receive(:[]).with('DD_ENHANCED_METRICS').and_return('true')
      expect(Datadog::Lambda.record_enhanced('foo', ctx)).to eq(true)
    end
  end
  context 'enhanced metrics output' do
    it 'prints enhanced metrics to the logs' do
      allow(ENV).to receive(:[]).with('DD_ENHANCED_METRICS').and_return('true')
      # rubocop:disable Metrics/LineLength
      expect do
        Datadog::Lambda.record_enhanced('invocations', ctx)
      end.to output(/"dd_lambda_layer:datadog-ruby#{layer_tag}","functionname:hello-dog-ruby-dev-helloRuby#{layer_tag}","region:us-east-1","account_id:172597598159","memorysize:128",/).to_stdout
      # rubocop:enable Metrics/LineLength
    end
  end

  describe '#configure_apm' do
    before { Datadog::Lambda.instance_variable_set(:@apm_configured, nil) }

    it 'applies later blocks without reapplying the Lambda defaults' do
      allow(Datadog).to receive(:configure)
      Datadog::Lambda.configure_apm
      Datadog::Lambda.configure_apm
      expect(Datadog).to have_received(:configure).once

      # A double fails on any setting other than the customer's.
      settings = double('settings')
      allow(Datadog).to receive(:configure).and_yield(settings)
      expect(settings).to receive(:service=).with('custom')
      Datadog::Lambda.configure_apm { |c| c.service = 'custom' }
    end
  end

  describe '#configure_apm feature flags base URL' do
    before { Datadog::Lambda.instance_variable_set(:@apm_configured, nil) }

    ff_url = 'DD_FEATURE_FLAGS_CONFIGURATION_SOURCE_AGENTLESS_BASE_URL'
    [
      [true, {}, 'http://127.0.0.1:8126'],
      [true, { 'DD_API_KEY' => '' }, 'http://127.0.0.1:8126'],
      [true, { 'DD_API_KEY' => '  ' }, 'http://127.0.0.1:8126'],
      [true, { 'DD_API_KEY_SECRET_ARN' => 'arn' }, 'http://127.0.0.1:8126'],
      [true, { 'DD_API_KEY' => 'key' }, nil],
      [true, { ff_url => 'http://custom' }, 'http://custom'],
      [false, {}, nil]
    ].each do |extension, env, expected|
      it "extension=#{extension} env=#{env} sets #{expected.inspect}" do
        stub_const('ENV', env.dup)
        allow(Datadog::Utils).to receive(:extension_running?).and_return(extension)
        allow(Datadog).to receive(:configure)

        Datadog::Lambda.configure_apm

        expect(ENV[ff_url]).to eq(expected)
      end
    end
  end
end

# rubocop:enable Metrics/BlockLength
