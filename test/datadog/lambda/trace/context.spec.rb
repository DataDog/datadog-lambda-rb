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
  def reconfigure_propagation
    Datadog.configuration.tracing.reset!
    Datadog.configure {}
  end

  around(:each) do |example|
    env_keys = %w[
      DD_TRACE_PROPAGATION_STYLE
      DD_TRACE_PROPAGATION_STYLE_EXTRACT
      DD_TRACE_PROPAGATION_BEHAVIOR_EXTRACT
      DD_TRACE_PROPAGATION_EXTRACT_FIRST
    ]
    saved = env_keys.to_h { |k| [k, ENV[k]] }
    env_keys.each { |k| ENV.delete(k) }
    reconfigure_propagation
    example.run
  ensure
    saved.each { |k, v| ENV[k] = v }
    reconfigure_propagation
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
    it 'returns nil sample_mode when missing sampling priority' do
      event = {
        'headers' => {
          'x-datadog-parent-id' => '797643193680388254',
          'x-datadog-trace-id' => '4110911582297405557'
        }
      }
      res = Datadog::Trace.read_trace_context_from_event(event)
      expect(res).to eq(
        trace_id: '4110911582297405557',
        parent_id: '797643193680388254',
        sample_mode: nil,
        source: Datadog::Trace::SOURCE_EVENT
      )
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
      expect(socket).to be_closed
    end
  end

  context 'send_xray_daemon_data' do
    it 'closes the socket if send raises an error' do
      socket = UDPSocket.open

      expect(UDPSocket).to receive(:open).and_return(socket)
      expect(socket).to receive(:send).and_raise(Errno::ECONNREFUSED)

      expect { Datadog::Trace.send_xray_daemon_data('{}') }.to raise_error(Errno::ECONNREFUSED)
      expect(socket).to be_closed
    end
  end

  context 'extract_trace_digest_from_event' do
    it 'preserves 128-bit trace_id, trace_origin, trace_state, and baggage on the returned TraceDigest' do
      full_trace_id_hex = '658c24f000000000390ce44db5e03875'
      event = {
        'headers' => {
          'traceparent' => "00-#{full_trace_id_hex}-0b11cc4230d3e09e-01",
          'tracestate' => 'dd=s:1;o:rum,foo=bar',
          'baggage' => 'userId=alice,tier=gold'
        }
      }
      digest = Datadog::Trace.extract_trace_digest_from_event(event)
      expect(digest).not_to be_nil
      expect(digest.trace_id).to eq(full_trace_id_hex.to_i(16))
      expect(digest.span_id).to eq('0b11cc4230d3e09e'.to_i(16))
      expect(digest.trace_origin).to eq('rum')
      expect(digest.trace_state).to eq('foo=bar')
      expect(digest.baggage).to include('userId' => 'alice', 'tier' => 'gold')

      context = Datadog::Trace.read_trace_context_from_event(event)
      expect(context).to eq(
        trace_id: '4110911582297405557',
        parent_id: '797643193680388254',
        sample_mode: Datadog::Trace::SAMPLE_MODE_AUTO_KEEP,
        source: Datadog::Trace::SOURCE_EVENT
      )
    end

    it 'returns a nil-trace_id TraceDigest for baggage-only headers while read_trace_context_from_event returns nil' do
      event = {
        'headers' => {
          'baggage' => 'userId=alice'
        }
      }
      digest = Datadog::Trace.extract_trace_digest_from_event(event)
      expect(digest).not_to be_nil
      expect(digest.trace_id).to be_nil
      expect(digest.baggage).to eq('userId' => 'alice')
      expect(Datadog::Trace.read_trace_context_from_event(event)).to be_nil
    end

    it 'falls back to build_http_propagator when Contrib::HTTP.extract raises RuntimeError' do
      event = {
        'headers' => {
          'x-datadog-parent-id' => '797643193680388254',
          'x-datadog-sampling-priority' => '2',
          'x-datadog-trace-id' => '4110911582297405557'
        }
      }
      allow(Datadog::Tracing::Contrib::HTTP).to receive(:extract)
        .and_raise(RuntimeError, 'Please invoke Datadog.configure at least once before calling this method')

      digest = Datadog::Trace.extract_trace_digest_from_event(event)
      expect(digest).not_to be_nil
      expect(digest.trace_id).to eq(4_110_911_582_297_405_557)
      expect(digest.span_id).to eq(797_643_193_680_388_254)
      expect(digest.trace_sampling_priority).to eq(Datadog::Trace::SAMPLE_MODE_USER_KEEP)
    end

    it 'falls back cleanly on pre-2.36 dd-trace-rb without propagation_behavior_extract' do
      event = {
        'headers' => {
          'x-datadog-parent-id' => '797643193680388254',
          'x-datadog-sampling-priority' => '2',
          'x-datadog-trace-id' => '4110911582297405557'
        }
      }
      allow(Datadog::Tracing::Contrib::HTTP).to receive(:extract)
        .and_raise(RuntimeError, 'Please invoke Datadog.configure at least once before calling this method')

      legacy_tracing = Struct.new(
        :propagation_style,
        :propagation_style_inject,
        :propagation_style_extract,
        :propagation_extract_first,
        keyword_init: true
      ).new(
        propagation_style: %w[datadog],
        propagation_style_inject: %w[datadog],
        propagation_style_extract: %w[datadog],
        propagation_extract_first: false
      )
      allow(legacy_tracing).to receive(:propagation_style).and_call_original
      allow(Datadog.configuration).to receive(:tracing).and_return(legacy_tracing)

      captured_kwargs = nil
      legacy_propagator_class = Class.new do
        define_method(:initialize) do |propagation_style_inject:, propagation_style_extract:,
                                       propagation_extract_first:|
          captured_kwargs = {
            propagation_style_inject:,
            propagation_style_extract:,
            propagation_extract_first:
          }
        end

        define_method(:extract) do |headers|
          Datadog::Tracing::TraceDigest.new(
            trace_id: headers['x-datadog-trace-id'].to_i,
            span_id: headers['x-datadog-parent-id'].to_i,
            trace_sampling_priority: headers['x-datadog-sampling-priority'].to_i
          )
        end
      end
      stub_const('Datadog::Tracing::Contrib::HTTP::Distributed::Propagation', legacy_propagator_class)

      digest = Datadog::Trace.extract_trace_digest_from_event(event)
      expect(legacy_tracing).to have_received(:propagation_style)
      expect(digest).not_to be_nil
      expect(digest.trace_id).to eq(4_110_911_582_297_405_557)
      expect(digest.span_id).to eq(797_643_193_680_388_254)
      expect(digest.trace_sampling_priority).to eq(Datadog::Trace::SAMPLE_MODE_USER_KEEP)
      expect(captured_kwargs).to eq(
        propagation_style_inject: %w[datadog],
        propagation_style_extract: %w[datadog],
        propagation_extract_first: false
      )
    end

    it 'does not fall back when Contrib::HTTP.extract raises an unrelated RuntimeError' do
      event = {
        'headers' => {
          'x-datadog-parent-id' => '797643193680388254',
          'x-datadog-sampling-priority' => '2',
          'x-datadog-trace-id' => '4110911582297405557'
        }
      }
      allow(Datadog::Tracing::Contrib::HTTP).to receive(:extract)
        .and_raise(RuntimeError, 'unexpected extraction failure')

      expect(Datadog::Trace).not_to receive(:build_http_propagator)
      expect(Datadog::Utils.logger).to receive(:debug).with(include('unexpected extraction failure'))
      expect(Datadog::Trace.extract_trace_digest_from_event(event)).to be_nil
    end

    it 'returns nil when a header value is not a String' do
      malformed_event = { 'headers' => { 'baggage' => 123 } }
      expect(Datadog::Trace.extract_trace_digest_from_event(malformed_event)).to be_nil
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
    let(:w3c_event) do
      {
        'headers' => {
          'traceparent' => '00-0000000000000000390ce44db5e03875-0b11cc4230d3e09e-01'
        }
      }
    end
    let(:b3_event) do
      {
        'headers' => {
          'b3' => '0000000000000000390ce44db5e03875-0b11cc4230d3e09e-1'
        }
      }
    end
    let(:b3multi_event) do
      {
        'headers' => {
          'X-B3-TraceId' => '0000000000000000390ce44db5e03875',
          'X-B3-SpanId' => '0b11cc4230d3e09e',
          'X-B3-Sampled' => '1'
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
    let(:expected_w3c_context) do
      {
        trace_id: '4110911582297405557',
        parent_id: '797643193680388254',
        sample_mode: Datadog::Trace::SAMPLE_MODE_AUTO_KEEP,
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

    it 'disables event extraction when DD_TRACE_PROPAGATION_STYLE_EXTRACT=none' do
      ENV['DD_TRACE_PROPAGATION_STYLE_EXTRACT'] = 'none'
      reconfigure_propagation
      expect(UDPSocket).not_to receive(:open)
      expect(Datadog::Trace.read_trace_context_from_event(event)).to be_nil
      expect(Datadog::Trace.extract_trace_context(event, false)).to be_nil
      expect(Datadog::Trace.extract_trace_context(event, true)).to eq(expected_xray_context)
    end

    it 'handles case-insensitivity, whitespace, and repeated none values' do
      ENV['DD_TRACE_PROPAGATION_STYLE_EXTRACT'] = ' NONE , none '
      reconfigure_propagation
      expect(Datadog.configuration.tracing.propagation_style_extract).to eq(%w[none none])
      expect(Datadog::Trace.read_trace_context_from_event(event)).to be_nil
      expect(Datadog::Trace.extract_trace_context(event, false)).to be_nil
    end

    it 'disables event extraction when DD_TRACE_PROPAGATION_STYLE=none' do
      ENV['DD_TRACE_PROPAGATION_STYLE'] = 'none'
      reconfigure_propagation
      expect(UDPSocket).not_to receive(:open)
      expect(Datadog::Trace.read_trace_context_from_event(event)).to be_nil
      expect(Datadog::Trace.extract_trace_context(event, false)).to be_nil
      expect(Datadog::Trace.extract_trace_context(event, true)).to eq(expected_xray_context)
    end

    it 'still extracts datadog headers when combined with none' do
      ENV['DD_TRACE_PROPAGATION_STYLE_EXTRACT'] = 'datadog,none'
      reconfigure_propagation
      expect(Datadog::Trace.read_trace_context_from_event(event)).to eq(expected_context)
    end

    it 'skips datadog headers and extracts traceparent when configured for tracecontext' do
      ENV['DD_TRACE_PROPAGATION_STYLE_EXTRACT'] = 'tracecontext'
      reconfigure_propagation
      expect(UDPSocket).not_to receive(:open)
      expect(Datadog::Trace.read_trace_context_from_event(event)).to be_nil
      expect(Datadog::Trace.extract_trace_context(event, false)).to be_nil
      expect(Datadog::Trace.extract_trace_context(event, true)).to eq(expected_xray_context)
      expect(Datadog::Trace.read_trace_context_from_event(w3c_event)).to eq(expected_w3c_context)
    end

    it 'extracts B3 single header when configured for b3' do
      ENV['DD_TRACE_PROPAGATION_STYLE_EXTRACT'] = 'b3'
      reconfigure_propagation
      expect(Datadog::Trace.read_trace_context_from_event(b3_event)).to eq(expected_w3c_context)
    end

    it 'extracts B3 multi headers when configured for b3multi' do
      ENV['DD_TRACE_PROPAGATION_STYLE_EXTRACT'] = 'b3multi'
      reconfigure_propagation
      expect(Datadog::Trace.read_trace_context_from_event(b3multi_event)).to eq(expected_w3c_context)
    end

    it 'extracts both datadog and traceparent headers by default' do
      expect(Datadog::Trace.read_trace_context_from_event(event)).to eq(expected_context)
      expect(Datadog::Trace.read_trace_context_from_event(w3c_event)).to eq(expected_w3c_context)
    end

    it 'honors programmatic Datadog.configure propagation_style_extract' do
      Datadog.configure { |c| c.tracing.propagation_style_extract = ['tracecontext'] }
      expect(Datadog::Trace.read_trace_context_from_event(event)).to be_nil
      expect(Datadog::Trace.read_trace_context_from_event(w3c_event)).to eq(expected_w3c_context)
    end
  end

  context 'xray nil guards' do
    around(:each) do |example|
      saved_xray = ENV[Datadog::Trace::XRAY_ENV_VAR]
      ENV.delete(Datadog::Trace::XRAY_ENV_VAR)
      example.run
    ensure
      ENV[Datadog::Trace::XRAY_ENV_VAR] = saved_xray
    end

    it 'returns nil from parse_xray_trace_context_header(nil)' do
      expect(Datadog::Trace.parse_xray_trace_context_header(nil)).to be_nil
    end

    it 'returns nil from read_trace_context_from_xray when env var is unset or incomplete' do
      expect(Datadog::Trace.read_trace_context_from_xray).to be_nil
      ENV[Datadog::Trace::XRAY_ENV_VAR] = 'Root=1-5ce31dc2-ffffffff390ce44db5e03875'
      expect(Datadog::Trace.read_trace_context_from_xray).to be_nil
    end

    it 'returns nil from generate_xray_metadata_subsegment and does not open UDPSocket when unset or incomplete' do
      context = { trace_id: '123', parent_id: '456', sample_mode: 2 }
      expect(UDPSocket).not_to receive(:open)
      expect(Datadog::Trace.generate_xray_metadata_subsegment(context)).to be_nil
      expect(Datadog::Trace.add_trace_context_to_xray(context)).to be_nil

      ENV[Datadog::Trace::XRAY_ENV_VAR] = 'Root=1-5ce31dc2-ffffffff390ce44db5e03875'
      expect(Datadog::Trace.generate_xray_metadata_subsegment(context)).to be_nil
      expect(Datadog::Trace.add_trace_context_to_xray(context)).to be_nil
    end

    it 'omits sampling-priority from xray metadata subsegment when sample_mode is nil' do
      ENV[Datadog::Trace::XRAY_ENV_VAR] =
        'Root=1-5ce31dc2-ffffffff390ce44db5e03875;Parent=0b11cc4230d3e09e;Sampled=1'
      context = { trace_id: '123', parent_id: '456', sample_mode: nil }
      parsed = JSON.parse(Datadog::Trace.generate_xray_metadata_subsegment(context))
      expect(parsed.dig('metadata', 'datadog', 'trace')).to eq(
        'parent-id' => '456',
        'trace-id' => '123'
      )
    end

    it 'returns nil from extract_trace_context when propagation style is none and xray env var is unset' do
      ENV['DD_TRACE_PROPAGATION_STYLE_EXTRACT'] = 'none'
      reconfigure_propagation
      event = {
        'headers' => {
          'x-datadog-parent-id' => '797643193680388254',
          'x-datadog-sampling-priority' => '2',
          'x-datadog-trace-id' => '4110911582297405557'
        }
      }
      expect(Datadog::Trace.extract_trace_context(event, true)).to be_nil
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
