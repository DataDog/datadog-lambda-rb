# frozen_string_literal: true

# rubocop:disable Metrics/BlockLength

require 'datadog/lambda'
require 'net/http'
require_relative '../../lambdacontextversion'

describe Datadog::Utils do
  let(:headers) do
    {
      'x-datadog-parent-id' => '797643193680388254',
      'x-datadog-sampling-priority' => '1',
      'x-datadog-trace-id' => '4110911582297405557',
      'x-datadog-origin' => 'lambda'
    }
  end

  let(:trace_context) do
    {
      trace_id: '4110911582297405557',
      sample_mode: '1',
      parent_id: '797643193680388254'
    }
  end

  describe '#send_start_invocation_request' do
    context 'when extension is running' do
      ctx = LambdaContextVersion.new
      before(:each) do
        # Stub the extension_running? method to return true
        allow(Datadog::Utils).to receive(:extension_running?).and_return(true)

        # Start tracing for active span
        @trace = Datadog::Tracing.trace('aws.lambda')
      end

      after(:each) do
        @trace.finish
      end

      it 'applies trace context from extension' do
        # Stub POST request to return a trace context
        all_headers = Datadog::Utils.request_headers
        all_headers['lambda-runtime-aws-request-id'] = ctx.aws_request_id
        expect(Net::HTTP).to receive(:post)
          .with(Datadog::Utils::START_INVOCATION_URI, 'null', all_headers) { headers }

        # Call the start request with an empty event
        digest = Datadog::Utils.send_start_invocation_request(event: nil, request_context: ctx)

        expect(digest.trace_id.to_s).to eq('4110911582297405557')
        expect(digest.span_id.to_s).to eq('797643193680388254')
        expect(digest.trace_sampling_priority.to_s).to eq('1')
      end

      it 'skips applying trace context when headers are not present' do
        # Stub POST request to return a trace context
        all_headers = Datadog::Utils.request_headers
        all_headers['lambda-runtime-aws-request-id'] = ctx.aws_request_id
        expect(Net::HTTP).to receive(:post)
          .with(Datadog::Utils::START_INVOCATION_URI, 'null', all_headers) { {} }

        # Call the start request with an empty event
        Datadog::Utils.send_start_invocation_request(event: nil, request_context: ctx)

        digest = Datadog::Tracing.active_trace.to_digest

        expect(digest.trace_id.to_s).not_to eq('4110911582297405557')
        expect(digest.span_id.to_s).not_to eq('797643193680388254')
      end

      it 'returns nil when the HTTP request raises StandardError' do
        expect(Net::HTTP).to receive(:post).and_raise(StandardError, 'connection refused')

        result = Datadog::Utils.send_start_invocation_request(event: nil, request_context: ctx)

        expect(result).to be_nil
      end
    end

    context 'when extension is not running' do
      ctx = LambdaContextVersion.new
      it 'does nothing' do
        result = Datadog::Utils.send_start_invocation_request(event: nil, request_context: ctx)
        expect(result).to eq(nil)
      end
    end
  end

  describe '#send_end_invocation_request' do
    context 'when extension is running' do
      ctx = LambdaContextVersion.new
      before(:each) do
        # Stub the extension_running? method to return true
        allow(Datadog::Utils).to receive(:extension_running?).and_return(true)

        # Start tracing for active span
        @trace = Datadog::Tracing.trace('aws.lambda')
      end

      after(:each) do
        @trace.finish
      end

      it 'sends post request as expected' do
        # Stub POST request to not do anything
        allow(Net::HTTP).to receive(:post) { nil }

        # Call the start request with an empty event
        Datadog::Utils.send_end_invocation_request(response: nil, span_id: nil, request_context: ctx)
      end

      it 'marks the request internal and keeps deleted parent_id absent through NetExtensions' do
        saved_context = Datadog::Trace.trace_context
        Datadog::Trace.trace_context = {
          trace_id: '4110911582297405557',
          parent_id: @trace.id.to_s,
          sample_mode: 1
        }

        captured_req = nil
        http_class = Class.new do
          define_method(:request) do |req, _body = nil|
            captured_req = req
          end
        end
        http_class.prepend(Datadog::Trace::NetExtensions)
        allow(Net::HTTP).to receive(:start).and_yield(http_class.new)

        Datadog::Utils.send_end_invocation_request(
          response: { ok: true },
          span_id: @trace.id,
          request_context: ctx
        )

        internal_header = Datadog::Core::Transport::Ext::HTTP::HEADER_DD_INTERNAL_UNTRACED_REQUEST
        expect(captured_req).to be_a(Net::HTTP::Post)
        expect(captured_req[internal_header]).to eq('1')
        expect(captured_req[Datadog::Utils::DD_SPAN_ID_HEADER]).to eq(@trace.id.to_s)
        expect(captured_req[Datadog::Utils::DD_PARENT_ID_HEADER]).to be_nil
      ensure
        Datadog::Trace.trace_context = saved_context
      end
    end

    context 'when extension is not running' do
      ctx = LambdaContextVersion.new
      it 'does nothing' do
        result = Datadog::Utils.send_end_invocation_request(response: nil, span_id: nil, request_context: ctx)
        expect(result).to eq(nil)
      end
    end
  end
end

# rubocop:enable Metrics/BlockLength
