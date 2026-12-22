# frozen_string_literal: true

# rubocop:disable Metrics/BlockLength

require 'datadog/lambda/trace/context'
require 'datadog/lambda/trace/constants'
require 'datadog/lambda/trace/listener'
require 'socket'
require_relative '../../lambdacontext'
require_relative '../../lambdacontextversion'
require_relative '../../lambdacontextalias'

describe Datadog::Trace do
  around(:each) do |example|
    env_keys = [
      Datadog::Trace::DD_TRACE_PROPAGATION_STYLE,
      Datadog::Trace::DD_TRACE_PROPAGATION_STYLE_EXTRACT
    ]
    saved = env_keys.to_h { |k| [k, ENV[k]] }
    env_keys.each { |k| ENV.delete(k) }
    example.run
  ensure
    saved.each { |k, v| ENV[k] = v }
  end

  context 'read_trace_context_from_event' do
    it 'can read well formed event with headers' do
      event = {
        'headers' => {
          'x-datadog-parent-id' => '797643193680388254',
          'x-datadog-sampling-priority' => '2',
          'x-datadog-trace-id' => '4110911582297405557'
        }
      }
      res = Datadog::Trace.read_trace_context_from_event(event)
      expect(res).to eq(
        trace_id: '4110911582297405557',
        parent_id: '797643193680388254',
        sample_mode: Datadog::Trace::SAMPLE_MODE_USER_KEEP,
        source: Datadog::Trace::SOURCE_EVENT
      )
    end

    it 'can read well formed headers with mixed casing' do
      event = {
        'headers' => {
          'X-Datadog-Parent-Id' => '797643193680388254',
          'X-Datadog-Sampling-Priority' => '2',
          'X-Datadog-Trace-Id' => '4110911582297405557'
        }
      }
      res = Datadog::Trace.read_trace_context_from_event(event)
      expect(res).to eq(
        trace_id: '4110911582297405557',
        parent_id: '797643193680388254',
        sample_mode: Datadog::Trace::SAMPLE_MODE_USER_KEEP,
        source: Datadog::Trace::SOURCE_EVENT
      )
    end

    it 'returns nil when missing trace id' do
      event = {
        'headers' => {
          'x-datadog-parent-id' => '797643193680388254',
          'x-datadog-sampling-priority' => '2'
        }
      }
      res = Datadog::Trace.read_trace_context_from_event(event)
      expect(res).to eq(nil)
    end
    it 'returns nil when missing parent id' do
      event = {
        'headers' => {
          'x-datadog-sampling-priority' => '2',
          'x-datadog-trace-id' => '4110911582297405557'
        }
      }
      res = Datadog::Trace.read_trace_context_from_event(event)
      expect(res).to eq(nil)
    end
    it 'returns nil when missing sampling priority' do
      event = {
        'headers' => {
          'x-datadog-parent-id' => '797643193680388254',
          'x-datadog-trace-id' => '4110911582297405557'
        }
      }
      res = Datadog::Trace.read_trace_context_from_event(event)
      expect(res).to eq(nil)
    end
    it 'returns nil when missing header values' do
      event = {}
      res = Datadog::Trace.read_trace_context_from_event(event)
      expect(res).to eq(nil)
    end
    it 'returns nil when event isn\'t and object' do
      event = 'some-value'
      res = Datadog::Trace.read_trace_context_from_event(event)
      expect(res).to eq(nil)
    end
  end

  context 'convert_to_apm_trace_id' do
    it 'converts an xray trace id to a APM trace ID' do
      xray_trace_id = '1-5ce31dc2-ffffffff390ce44db5e03875'
      trace_id = Datadog::Trace.convert_to_apm_trace_id(xray_trace_id)
      expect(trace_id).to eq('4110911582297405557')
    end

    it 'converts an xray trace id to a APM trace ID by taking last 63 bits' do
      # 64th bit is 1, (b -> [1]011), gets cropped off
      xray_trace_id = '1-5ce31dc2-ffffffffb90ce44db5e03875'
      trace_id = Datadog::Trace.convert_to_apm_trace_id(xray_trace_id)
      expect(trace_id).to eq('4110911582297405557')
    end

    it 'returns nil when xray trace id is too short' do
      xray_trace_id = '1-5ce31dc2-5e03875'
      trace_id = Datadog::Trace.convert_to_apm_trace_id(xray_trace_id)
      expect(trace_id).to eq(nil)
    end

    it 'returns nil when xray trace id is in an invalid format' do
      xray_trace_id = '1-2c779014b90ce44db5e03875'
      trace_id = Datadog::Trace.convert_to_apm_trace_id(xray_trace_id)
      expect(trace_id).to eq(nil)
    end
    it 'returns nil when xray trace id uses invalid characters' do
      xray_trace_id = '1-5ce31dc2-c779014b90ce44db5e03875;'
      trace_id = Datadog::Trace.convert_to_apm_trace_id(xray_trace_id)
      expect(trace_id).to eq(nil)
    end
  end

  context 'convert_to_apm_trace_id' do
    it 'converts an xray parent ID to an APM parent ID' do
      xray_parent_id = '0b11cc4230d3e09e'
      parent_id = Datadog::Trace.convert_to_apm_parent_id(xray_parent_id)
      expect(parent_id).to eq('797643193680388254')
    end

    it 'returns nil when parent ID uses invalid characters' do
      xray_parent_id = ';79014b90ce44db5e0;875'
      parent_id = Datadog::Trace.convert_to_apm_parent_id(xray_parent_id)
      expect(parent_id).to eq(nil)
    end
    it 'returns undefined when parent ID is wrong size' do
      xray_parent_id = '5e03875'
      parent_id = Datadog::Trace.convert_to_apm_parent_id(xray_parent_id)
      expect(parent_id).to eq(nil)
    end
  end

  context 'read_trace_context_from_xray' do
    after(:all) { ENV.delete(Datadog::Trace::XRAY_ENV_VAR) }
    it 'reads the parent id and trace id from X-Ray' do
      trace_id = '1-5ce31dc2-ffffffff390ce44db5e03875'
      parent_id = '0b11cc4230d3e09e'
      ENV[Datadog::Trace::XRAY_ENV_VAR] =
        "Root=#{trace_id};Parent=#{parent_id};Sampled=1"
      res = Datadog::Trace.read_trace_context_from_xray
      expect(res).to eq(
        trace_id: '4110911582297405557',
        parent_id: '797643193680388254',
        sample_mode: Datadog::Trace::SAMPLE_MODE_USER_KEEP,
        source: Datadog::Trace::SOURCE_XRAY
      )
    end
  end

  context 'extract_trace_context' do
    after(:all) { ENV.delete(Datadog::Trace::XRAY_ENV_VAR) }

    it 'writes metadata to X-Ray if tracing headers are on event' do
      trace_id = '1-5ce31dc2-ffffffff390ce44db5e03875'
      parent_id = '0b11cc4230d3e09e'
      ENV[Datadog::Trace::XRAY_ENV_VAR] =
        "Root=#{trace_id};Parent=#{parent_id};Sampled=1"

      socket = UDPSocket.open

      expect(UDPSocket).to receive(:open).and_return(socket)
      expect(socket).to receive(:send).with(
        include('parent-id":"797643193680388254","sampling-priority":"2","trace-id":"4110911582297405557"'),
        0,
        '127.0.0.1',
        2000
      )

      event = {
        'headers' => {
          'X-Datadog-Parent-Id' => '797643193680388254',
          'X-Datadog-Sampling-Priority' => '2',
          'X-Datadog-Trace-Id' => '4110911582297405557'
        }
      }
      res = Datadog::Trace.extract_trace_context(event, true)
      expect(res).to eq(
        trace_id: '4110911582297405557',
        parent_id: '797643193680388254',
        sample_mode: Datadog::Trace::SAMPLE_MODE_USER_KEEP,
        source: Datadog::Trace::SOURCE_EVENT
      )
    end
  end

  context 'propagation style configuration' do
    let(:event) do
      {
        'headers' => {
          'x-datadog-parent-id' => '797643193680388254',
          'x-datadog-sampling-priority' => '2',
          'x-datadog-trace-id' => '4110911582297405557'
        }
      }
    end
    let(:expected_context) do
      {
        trace_id: '4110911582297405557',
        parent_id: '797643193680388254',
        sample_mode: Datadog::Trace::SAMPLE_MODE_USER_KEEP,
        source: Datadog::Trace::SOURCE_EVENT
      }
    end
    let(:expected_xray_context) do
      {
        trace_id: '4110911582297405557',
        parent_id: '797643193680388254',
        sample_mode: Datadog::Trace::SAMPLE_MODE_USER_KEEP,
        source: Datadog::Trace::SOURCE_XRAY
      }
    end

    around(:each) do |example|
      saved_xray = ENV[Datadog::Trace::XRAY_ENV_VAR]
      ENV[Datadog::Trace::XRAY_ENV_VAR] =
        'Root=1-5ce31dc2-ffffffff390ce44db5e03875;Parent=0b11cc4230d3e09e;Sampled=1'
      example.run
    ensure
      ENV[Datadog::Trace::XRAY_ENV_VAR] = saved_xray
    end

    it 'disables datadog event extraction when DD_TRACE_PROPAGATION_STYLE_EXTRACT=none' do
      ENV[Datadog::Trace::DD_TRACE_PROPAGATION_STYLE_EXTRACT] = 'none'
      expect(UDPSocket).not_to receive(:open)
      expect(Datadog::Trace.read_trace_context_from_event(event)).to be_nil
      expect(Datadog::Trace.extract_trace_context(event, false)).to be_nil
      expect(Datadog::Trace.extract_trace_context(event, true)).to eq(expected_xray_context)
    end

    it 'handles case-insensitivity, whitespace, and repeated none values' do
      ENV[Datadog::Trace::DD_TRACE_PROPAGATION_STYLE_EXTRACT] = ' NONE , none '
      expect(Datadog::Trace.read_trace_context_from_event(event)).to be_nil
      expect(Datadog::Trace.extract_trace_context(event, false)).to be_nil
    end

    it 'disables datadog event extraction when DD_TRACE_PROPAGATION_STYLE=none' do
      ENV[Datadog::Trace::DD_TRACE_PROPAGATION_STYLE] = 'none'
      expect(UDPSocket).not_to receive(:open)
      expect(Datadog::Trace.read_trace_context_from_event(event)).to be_nil
      expect(Datadog::Trace.extract_trace_context(event, false)).to be_nil
      expect(Datadog::Trace.extract_trace_context(event, true)).to eq(expected_xray_context)
    end

    it 'falls back to DD_TRACE_PROPAGATION_STYLE when EXTRACT is blank' do
      ENV[Datadog::Trace::DD_TRACE_PROPAGATION_STYLE_EXTRACT] = '  '
      ENV[Datadog::Trace::DD_TRACE_PROPAGATION_STYLE] = 'none'
      expect(Datadog::Trace.read_trace_context_from_event(event)).to be_nil
    end

    it 'falls back to default datadog style when EXTRACT is blank and STYLE is unset' do
      ENV[Datadog::Trace::DD_TRACE_PROPAGATION_STYLE_EXTRACT] = '  '
      expect(Datadog::Trace.read_trace_context_from_event(event)).to eq(expected_context)
    end

    it 'falls back to default datadog style when both EXTRACT and STYLE are blank' do
      ENV[Datadog::Trace::DD_TRACE_PROPAGATION_STYLE_EXTRACT] = '  '
      ENV[Datadog::Trace::DD_TRACE_PROPAGATION_STYLE] = '  '
      expect(Datadog::Trace.read_trace_context_from_event(event)).to eq(expected_context)
    end

    it 'lets DD_TRACE_PROPAGATION_STYLE_EXTRACT=datadog override DD_TRACE_PROPAGATION_STYLE=none' do
      ENV[Datadog::Trace::DD_TRACE_PROPAGATION_STYLE] = 'none'
      ENV[Datadog::Trace::DD_TRACE_PROPAGATION_STYLE_EXTRACT] = 'Datadog'
      expect(Datadog::Trace.read_trace_context_from_event(event)).to eq(expected_context)
    end

    it 'lets DD_TRACE_PROPAGATION_STYLE_EXTRACT=none override DD_TRACE_PROPAGATION_STYLE=datadog' do
      ENV[Datadog::Trace::DD_TRACE_PROPAGATION_STYLE] = 'datadog'
      ENV[Datadog::Trace::DD_TRACE_PROPAGATION_STYLE_EXTRACT] = 'none'
      expect(Datadog::Trace.read_trace_context_from_event(event)).to be_nil
    end

    it 'still extracts datadog headers when combined with none' do
      ENV[Datadog::Trace::DD_TRACE_PROPAGATION_STYLE_EXTRACT] = 'datadog,none'
      expect(Datadog::Trace.read_trace_context_from_event(event)).to eq(expected_context)
    end

    it 'skips datadog event headers when only non-datadog styles are configured' do
      ENV[Datadog::Trace::DD_TRACE_PROPAGATION_STYLE_EXTRACT] = 'tracecontext'
      expect(UDPSocket).not_to receive(:open)
      expect(Datadog::Trace.read_trace_context_from_event(event)).to be_nil
      expect(Datadog::Trace.extract_trace_context(event, false)).to be_nil
      expect(Datadog::Trace.extract_trace_context(event, true)).to eq(expected_xray_context)
    end

    it 'disables datadog event headers when EXTRACT is comma-only even if STYLE=datadog' do
      ENV[Datadog::Trace::DD_TRACE_PROPAGATION_STYLE] = 'datadog'
      ENV[Datadog::Trace::DD_TRACE_PROPAGATION_STYLE_EXTRACT] = ','
      expect(Datadog::Trace.read_trace_context_from_event(event)).to be_nil
    end

    it 'extracts by default when neither env var is set' do
      expect(Datadog::Trace.read_trace_context_from_event(event)).to eq(expected_context)
    end
  end

  context 'get_option_tags_for_function' do
    ctx = LambdaContext.new
    listener = Datadog::Trace::Listener.new(
      handler_name: 'foo',
      function_name: 'bar',
      patch_http: true,
      merge_xray_traces: false
    )
    it 'gets tags for function with no alias or version' do
      res = listener.send(:get_option_tags, request_context: ctx, cold_start: false)
      expect(res).to eq(
        tags: {
          cold_start: false,
          function_arn: 'arn:aws:lambda:us-east-1:172597598159:function:hello-dog-ruby-dev-hello',
          request_id: 'dcbfed85-c904-4367-bd54-984ca201ef47',
          resource_names: "hello-dog-ruby-dev-helloRuby#{RUBY_VERSION[0, 3].tr('.', '')}",
          functionname: "hello-dog-ruby-dev-helloRuby#{RUBY_VERSION[0, 3].tr('.', '')}".downcase,
          function_version: '$LATEST'
        }
      )
    end
  end

  context 'get_option_tags_for_function_with_version' do
    ctx = LambdaContextVersion.new
    listener = Datadog::Trace::Listener.new(
      handler_name: 'foo',
      function_name: 'bar',
      patch_http: true,
      merge_xray_traces: false
    )
    it 'gets tags for function with specific version' do
      res = listener.send(:get_option_tags, request_context: ctx, cold_start: false)
      expect(res).to eq(
        tags: {
          cold_start: false,
          function_arn: 'arn:aws:lambda:us-east-1:172597598159:function:ruby-test',
          request_id: 'dcbfed85-c904-4367-bd54-984ca201ef47',
          resource_names: 'Ruby-test',
          functionname: 'ruby-test',
          function_version: '1'
        }
      )
    end
  end

  context 'get_option_tags_for_function_with_alias' do
    ctx = LambdaContextAlias.new
    listener = Datadog::Trace::Listener.new(
      handler_name: 'foo',
      function_name: 'bar',
      patch_http: true,
      merge_xray_traces: false
    )
    it 'gets tags for function with alias' do
      res = listener.send(:get_option_tags, request_context: ctx, cold_start: false)
      expect(res).to eq(
        tags: {
          cold_start: false,
          function_arn: 'arn:aws:lambda:us-east-1:172597598159:function:ruby-test',
          request_id: 'dcbfed85-c904-4367-bd54-984ca201ef47',
          resource_names: 'Ruby-test',
          functionname: 'ruby-test',
          function_version: 'my-alias'
        }
      )
    end
  end
end

# rubocop:enable Metrics/BlockLength
