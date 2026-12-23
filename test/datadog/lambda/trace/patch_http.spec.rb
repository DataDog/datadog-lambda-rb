# frozen_string_literal: true

require 'datadog/lambda'
require 'net/http'

RSpec.describe Datadog::Trace::NetExtensions do
  let(:http_ext) { Datadog::Core::Transport::Ext::HTTP }
  let(:trace_context) do
    {
      trace_id: '111222333',
      parent_id: '444555666',
      sample_mode: 1
    }
  end
  let(:http_class) do
    klass = Class.new do
      attr_reader :captured_req, :captured_body

      def request(req, body = nil)
        @captured_req = req
        @captured_body = body
        yield :response if block_given?
        :sentinel
      end
    end
    klass.prepend(described_class)
    klass
  end
  let(:client) { http_class.new }

  before do
    @saved_context = Datadog::Trace.trace_context
    Datadog::Trace.trace_context = trace_context
  end

  after do
    Datadog::Trace.trace_context = @saved_context
  end

  it 'injects trace headers into regular Net::HTTP::Get requests' do
    req = Net::HTTP::Get.new(URI('https://example.com/test'))

    result = client.request(req)

    expect(result).to eq(:sentinel)
    expect(req[Datadog::Trace::DD_TRACE_ID_HEADER]).to eq('111222333')
    expect(req[Datadog::Trace::DD_PARENT_ID_HEADER]).to eq('444555666')
    expect(req[Datadog::Trace::DD_SAMPLING_PRIORITY_HEADER]).to eq('1')
  end

  it 'injects trace headers into regular Net::HTTP::Post requests' do
    req = Net::HTTP::Post.new(URI('https://example.com/test'))

    result = client.request(req, 'payload')

    expect(result).to eq(:sentinel)
    expect(client.captured_body).to eq('payload')
    expect(req[Datadog::Trace::DD_TRACE_ID_HEADER]).to eq('111222333')
    expect(req[Datadog::Trace::DD_PARENT_ID_HEADER]).to eq('444555666')
    expect(req[Datadog::Trace::DD_SAMPLING_PRIORITY_HEADER]).to eq('1')
  end

  it 'skips injection for start-invocation style symbol internal header' do
    headers = {
      http_ext::HEADER_DD_INTERNAL_UNTRACED_REQUEST.to_sym => 'true',
      'lambda-runtime-aws-request-id' => 'req-123'
    }
    req = Net::HTTP::Post.new(Datadog::Utils::START_INVOCATION_URI, headers)

    client.request(req)

    expect(req[http_ext::HEADER_DD_INTERNAL_UNTRACED_REQUEST]).to eq('true')
    expect(req['lambda-runtime-aws-request-id']).to eq('req-123')
    expect(req[Datadog::Trace::DD_TRACE_ID_HEADER]).to be_nil
    expect(req[Datadog::Trace::DD_PARENT_ID_HEADER]).to be_nil
    expect(req[Datadog::Trace::DD_SAMPLING_PRIORITY_HEADER]).to be_nil
  end

  it 'skips injection for end-invocation style numeric internal header and keeps parent_id absent' do
    req = Net::HTTP::Post.new(Datadog::Utils::END_INVOCATION_URI)
    req[http_ext::HEADER_DD_INTERNAL_UNTRACED_REQUEST] = 1
    req[Datadog::Trace::DD_TRACE_ID_HEADER] = '999888777'
    req[Datadog::Trace::DD_SAMPLING_PRIORITY_HEADER] = '2'
    req[Datadog::Utils::DD_SPAN_ID_HEADER] = '555444333'

    client.request(req)

    expect(req[http_ext::HEADER_DD_INTERNAL_UNTRACED_REQUEST]).to eq('1')
    expect(req[Datadog::Trace::DD_TRACE_ID_HEADER]).to eq('999888777')
    expect(req[Datadog::Trace::DD_SAMPLING_PRIORITY_HEADER]).to eq('2')
    expect(req[Datadog::Utils::DD_SPAN_ID_HEADER]).to eq('555444333')
    expect(req[Datadog::Trace::DD_PARENT_ID_HEADER]).to be_nil
  end

  it 'skips injection when HEADER_META_TRACER_VERSION is present' do
    req = Net::HTTP::Post.new(URI('https://example.com/internal'))
    req[http_ext::HEADER_META_TRACER_VERSION] = '1.0.0'

    client.request(req)

    expect(req[Datadog::Trace::DD_TRACE_ID_HEADER]).to be_nil
    expect(req[Datadog::Trace::DD_PARENT_ID_HEADER]).to be_nil
    expect(req[Datadog::Trace::DD_SAMPLING_PRIORITY_HEADER]).to be_nil
  end

  it 'delegates without raising when request does not respond to []' do
    req = Object.new

    result = client.request(req)

    expect(result).to eq(:sentinel)
    expect(client.captured_req).to equal(req)
  end

  it 'rescues and logs when internal_request? raises StandardError, then delegates to super' do
    req = Net::HTTP::Get.new(URI('https://example.com/test'))
    allow(req).to receive(:[]).and_raise(StandardError, 'header read failed')
    expect(Datadog::Utils.logger).to receive(:debug).with(include('header read failed'))

    result = client.request(req)

    expect(result).to eq(:sentinel)
    expect(client.captured_req).to equal(req)
  end

  it 'propagates errors raised by super' do
    failing_class = Class.new do
      def request(_req, _body = nil)
        raise IOError, 'network failure'
      end
    end
    failing_class.prepend(described_class)
    req = Net::HTTP::Get.new(URI('https://example.com/test'))

    expect { failing_class.new.request(req) }.to raise_error(IOError, 'network failure')
  end

  it 'lazily resolves sampling priority via to_digest for a new root trace' do
    Datadog::Tracing.trace('aws.lambda') do |span|
      active_trace = Datadog::Tracing.active_trace
      Datadog::Trace.trace_context = Datadog::Trace.trace_context_from_span(span)
      expect(active_trace.sampling_priority).to be_nil
      expect(active_trace).to receive(:to_digest).and_call_original

      req = Net::HTTP::Get.new(URI('https://example.com/test'))
      client.request(req)

      expect(active_trace.sampling_priority).not_to be_nil
      expect(req[Datadog::Trace::DD_SAMPLING_PRIORITY_HEADER]).to eq(active_trace.sampling_priority.to_s)
      expect(Datadog::Trace.trace_context[:sample_mode]).to be_nil
    end
  end

  it 'reflects in-flight keep! decision on outgoing requests' do
    Datadog::Tracing.trace('aws.lambda') do |span|
      active_trace = Datadog::Tracing.active_trace
      Datadog::Trace.trace_context = Datadog::Trace.trace_context_from_span(span).merge(
        sample_mode: Datadog::Trace::SAMPLE_MODE_AUTO_KEEP
      )
      active_trace.keep!

      req = Net::HTTP::Get.new(URI('https://example.com/test'))
      client.request(req)

      expect(req[Datadog::Trace::DD_SAMPLING_PRIORITY_HEADER]).to eq('2')
    end
  end

  it 'preserves manual sample_mode and skips to_digest when active trace does not match' do
    Datadog::Tracing.trace('unrelated.trace') do
      active_trace = Datadog::Tracing.active_trace
      expect(active_trace).not_to receive(:to_digest)

      req = Net::HTTP::Get.new(URI('https://example.com/test'))
      client.request(req)

      expect(req[Datadog::Trace::DD_SAMPLING_PRIORITY_HEADER]).to eq('1')
    end
  end
end
