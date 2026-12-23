# frozen_string_literal: true

require 'datadog/lambda'
require 'datadog/lambda/trace/listener'
require_relative '../../lambdacontextversion'
require_relative 'propagation_helper'

RSpec.describe Datadog::Trace::Listener do
  include_context 'isolated propagation env'
  subject(:listener) do
    described_class.new(handler_name: 'h', function_name: 'f', patch_http: false, merge_xray_traces:)
  end
  let(:merge_xray_traces) { false }

  describe '#on_start' do
    let(:ctx) { LambdaContextVersion.new }
    let(:xray_header) { 'Root=1-5ce31dc2-ffffffff390ce44db5e03875;Parent=0b11cc4230d3e09e;Sampled=1' }
    let(:conflicting_event) do
      {
        'headers' => {
          'x-datadog-trace-id' => '9999999',
          'x-datadog-parent-id' => '8888888',
          'x-datadog-sampling-priority' => '0'
        }
      }
    end
    let(:event) do
      {
        'headers' => {
          'x-datadog-trace-id' => '4110911582297405557',
          'x-datadog-parent-id' => '797643193680388254',
          'x-datadog-sampling-priority' => '2'
        }
      }
    end

    before do
      @saved_xray = ENV[Datadog::Trace::XRAY_ENV_VAR]
      @saved_context = Datadog::Trace.trace_context
      ENV.delete(Datadog::Trace::XRAY_ENV_VAR)
      Datadog::Trace.trace_context = nil
      allow(Datadog::Lambda::AppSec).to receive(:on_start).and_return(nil)
    end

    after do
      listener.instance_variable_get(:@trace)&.finish
      ENV[Datadog::Trace::XRAY_ENV_VAR] = @saved_xray
      Datadog::Trace.trace_context = @saved_context
    end

    context 'in Extension mode' do
      before do
        allow(Datadog::Utils).to receive(:extension_running?).and_return(true)
      end

      it 'uses extension TraceDigest without overwriting from event headers or setting _dd.parent_source' do
        digest = Datadog::Tracing::TraceDigest.new(
          trace_id: 111_222_333,
          span_id: 444_555_666,
          trace_sampling_priority: Datadog::Trace::SAMPLE_MODE_AUTO_KEEP
        )
        allow(Datadog::Utils).to receive(:send_start_invocation_request).and_return(digest)
        expect(Datadog::Trace).not_to receive(:extract_trace_digest_from_event)
        expect(Datadog::Trace).not_to receive(:apply_datadog_trace_context)
        expect(Datadog::Trace).to receive(:add_trace_context_to_xray).with(
          {
            trace_id: '111222333',
            parent_id: '444555666',
            sample_mode: Datadog::Trace::SAMPLE_MODE_AUTO_KEEP
          }
        )

        listener.on_start(event: conflicting_event, request_context: ctx, cold_start: false)

        span = listener.instance_variable_get(:@trace)
        active_trace = Datadog::Tracing.active_trace
        expect(span.trace_id).to eq(111_222_333)
        expect(active_trace.id).to eq(111_222_333)
        expect(span.get_tag('_dd.parent_source')).to be_nil

        Datadog::Tracing.trace('child.op') do |child|
          expect(child.trace_id).to eq(111_222_333)
          expect(child.parent_id).to eq(span.id)
        end

        expect(Datadog::Lambda.trace_context).to eq(
          trace_id: '111222333',
          parent_id: span.id.to_s,
          sample_mode: Datadog::Trace::SAMPLE_MODE_AUTO_KEEP
        )
      end

      it 'uses span id as X-Ray parent_id when extension span_id is nil and rescues X-Ray errors' do
        digest = Datadog::Tracing::TraceDigest.new(
          trace_id: 111_222_333,
          span_id: nil,
          trace_sampling_priority: Datadog::Trace::SAMPLE_MODE_USER_KEEP
        )
        allow(Datadog::Utils).to receive(:send_start_invocation_request).and_return(digest)
        expect(Datadog::Trace).to receive(:add_trace_context_to_xray) do |context|
          span = listener.instance_variable_get(:@trace)
          expect(context).to eq(
            trace_id: '111222333',
            parent_id: span.id.to_s,
            sample_mode: Datadog::Trace::SAMPLE_MODE_USER_KEEP
          )
          raise StandardError, 'udp failure'
        end

        expect { listener.on_start(event: {}, request_context: ctx, cold_start: false) }.not_to raise_error
      end

      it 'preserves 128-bit trace_id on span while writing low 64-bit trace_id to trace_context and X-Ray' do
        full_trace_id = '658c24f000000000390ce44db5e03875'.to_i(16)
        low_trace_id = '4110911582297405557'
        digest = Datadog::Tracing::TraceDigest.new(
          trace_id: full_trace_id,
          span_id: 797_643_193_680_388_254,
          trace_sampling_priority: Datadog::Trace::SAMPLE_MODE_AUTO_KEEP
        )
        allow(Datadog::Utils).to receive(:send_start_invocation_request).and_return(digest)
        expect(Datadog::Trace).to receive(:add_trace_context_to_xray).with(
          {
            trace_id: low_trace_id,
            parent_id: '797643193680388254',
            sample_mode: Datadog::Trace::SAMPLE_MODE_AUTO_KEEP
          }
        )

        listener.on_start(event: {}, request_context: ctx, cold_start: false)

        span = listener.instance_variable_get(:@trace)
        expect(span.trace_id).to eq(full_trace_id)
        expect(Datadog::Lambda.trace_context).to eq(
          trace_id: low_trace_id,
          parent_id: span.id.to_s,
          sample_mode: Datadog::Trace::SAMPLE_MODE_AUTO_KEEP
        )
      end

      it 'clears stale trace_context before calling send_start_invocation_request' do
        Datadog::Trace.trace_context = {
          trace_id: '123',
          parent_id: '456',
          sample_mode: 1
        }
        observed_context = :unset
        allow(Datadog::Utils).to receive(:send_start_invocation_request) do
          observed_context = Datadog::Trace.trace_context
          nil
        end

        listener.on_start(event: {}, request_context: ctx, cold_start: false)

        expect(observed_context).to be_nil
      end

      it 'starts a new root trace when extension returns nil and merge_xray_traces is false' do
        allow(Datadog::Utils).to receive(:send_start_invocation_request).and_return(nil)
        expect(Datadog::Trace).not_to receive(:add_trace_context_to_xray)

        listener.on_start(event: conflicting_event, request_context: ctx, cold_start: false)

        span = listener.instance_variable_get(:@trace)
        expect(span.trace_id).not_to eq(9_999_999)
        expect(span.get_tag('_dd.parent_source')).to be_nil
        expect(Datadog::Lambda.trace_context[:trace_id]).not_to be_nil
        expect(Datadog::Lambda.trace_context[:parent_id]).to eq(span.id.to_s)
      end

      it 'defers sampling on start and refreshes trace_context after on_end finishes the trace' do
        allow(Datadog::Utils).to receive(:send_start_invocation_request).and_return(nil)
        allow(Datadog::Utils).to receive(:send_end_invocation_request).and_return(nil)
        allow(Datadog::Lambda::AppSec).to receive(:on_finish).and_return(nil)

        listener.on_start(event: {}, request_context: ctx, cold_start: false)

        active_trace = Datadog::Tracing.active_trace
        expect(active_trace.sampling_priority).to be_nil
        expect(Datadog::Trace.trace_context[:sample_mode]).to be_nil

        listener.on_end(response: { ok: true }, request_context: ctx)

        expect(active_trace.sampling_priority).not_to be_nil
        expect(Datadog::Trace.trace_context[:sample_mode]).to eq(active_trace.sampling_priority)
        expect(Datadog::Lambda.trace_context[:sample_mode]).to eq(active_trace.sampling_priority)
      end

      it 'resolves sample_mode via to_digest when trace_context is called during an undecided root trace' do
        allow(Datadog::Utils).to receive(:send_start_invocation_request).and_return(nil)
        allow(Datadog::Utils).to receive(:send_end_invocation_request).and_return(nil)
        allow(Datadog::Lambda::AppSec).to receive(:on_finish).and_return(nil)

        listener.on_start(event: {}, request_context: ctx, cold_start: false)

        active_trace = Datadog::Tracing.active_trace
        expect(active_trace.sampling_priority).to be_nil
        expect(active_trace).to receive(:to_digest).and_call_original

        result = Datadog::Lambda.trace_context

        expect(active_trace.sampling_priority).not_to be_nil
        expect(result[:sample_mode]).to eq(active_trace.sampling_priority)
        expect(Datadog::Trace.trace_context[:sample_mode]).to be_nil

        listener.on_end(response: { ok: true }, request_context: ctx)
      end

      it 'exposes live keep! decision without calling to_digest and keeps it after on_end' do
        allow(Datadog::Utils).to receive(:send_start_invocation_request).and_return(nil)
        allow(Datadog::Utils).to receive(:send_end_invocation_request).and_return(nil)
        allow(Datadog::Lambda::AppSec).to receive(:on_finish).and_return(nil)

        listener.on_start(event: {}, request_context: ctx, cold_start: false)

        active_trace = Datadog::Tracing.active_trace
        active_trace.keep!
        expect(active_trace).not_to receive(:to_digest)
        expect(Datadog::Lambda.trace_context[:sample_mode]).to eq(Datadog::Trace::SAMPLE_MODE_USER_KEEP)

        listener.on_end(response: { ok: true }, request_context: ctx)

        expect(Datadog::Lambda.trace_context[:sample_mode]).to eq(Datadog::Trace::SAMPLE_MODE_USER_KEEP)
      end

      context 'when merge_xray_traces is true' do
        let(:merge_xray_traces) { true }

        it 'falls back to X-Ray when extension returns nil' do
          ENV[Datadog::Trace::XRAY_ENV_VAR] = xray_header
          allow(Datadog::Utils).to receive(:send_start_invocation_request).and_return(nil)
          expect(Datadog::Trace).not_to receive(:add_trace_context_to_xray)

          listener.on_start(event: conflicting_event, request_context: ctx, cold_start: false)

          span = listener.instance_variable_get(:@trace)
          expect(span.trace_id).to eq(4_110_911_582_297_405_557)
          expect(span.parent_id).to eq(797_643_193_680_388_254)
          expect(span.get_tag('_dd.parent_source')).to eq(Datadog::Trace::SOURCE_XRAY)
          expect(Datadog::Lambda.trace_context).to eq(
            trace_id: '4110911582297405557',
            parent_id: span.id.to_s,
            sample_mode: Datadog::Trace::SAMPLE_MODE_USER_KEEP,
            source: Datadog::Trace::SOURCE_XRAY
          )
        end

        it 'does not raise and starts a new root trace when X-Ray env var is unset' do
          allow(Datadog::Utils).to receive(:send_start_invocation_request).and_return(nil)
          expect { listener.on_start(event: {}, request_context: ctx, cold_start: false) }.not_to raise_error
          span = listener.instance_variable_get(:@trace)
          expect(span).not_to be_nil
          expect(span.get_tag('_dd.parent_source')).to be_nil
        end
      end
    end

    context 'in Forwarder mode' do
      before do
        allow(Datadog::Utils).to receive(:extension_running?).and_return(false)
      end

      it 'extracts Datadog headers via continue_from without apply_datadog_trace_context' do
        expect(Datadog::Trace).not_to receive(:apply_datadog_trace_context)
        expect(Datadog::Trace).to receive(:add_trace_context_to_xray).with(
          {
            trace_id: '4110911582297405557',
            parent_id: '797643193680388254',
            sample_mode: Datadog::Trace::SAMPLE_MODE_USER_KEEP,
            source: Datadog::Trace::SOURCE_EVENT
          }
        ).and_raise(StandardError, 'udp failure')

        expect { listener.on_start(event:, request_context: ctx, cold_start: false) }.not_to raise_error

        span = listener.instance_variable_get(:@trace)
        active_trace = Datadog::Tracing.active_trace
        expect(span.trace_id).to eq(4_110_911_582_297_405_557)
        expect(active_trace.id).to eq(4_110_911_582_297_405_557)
        expect(span.get_tag('_dd.parent_source')).to eq(Datadog::Trace::SOURCE_EVENT)

        Datadog::Tracing.trace('child.op') do |child|
          expect(child.trace_id).to eq(4_110_911_582_297_405_557)
          expect(child.parent_id).to eq(span.id)
        end

        expect(Datadog::Lambda.trace_context).to eq(
          trace_id: '4110911582297405557',
          parent_id: '797643193680388254',
          sample_mode: Datadog::Trace::SAMPLE_MODE_USER_KEEP,
          source: Datadog::Trace::SOURCE_EVENT
        )
      end

      it 'extracts W3C traceparent and baggage headers preserving full 128-bit trace_id' do
        full_trace_id_hex = '658c24f000000000390ce44db5e03875'
        w3c_event = {
          'headers' => {
            'traceparent' => "00-#{full_trace_id_hex}-0b11cc4230d3e09e-01",
            'baggage' => 'userId=alice'
          }
        }
        allow(Datadog::Trace).to receive(:add_trace_context_to_xray)

        listener.on_start(event: w3c_event, request_context: ctx, cold_start: false)

        span = listener.instance_variable_get(:@trace)
        active_trace = Datadog::Tracing.active_trace
        expect(span.trace_id).to eq(full_trace_id_hex.to_i(16))
        expect(active_trace.id).to eq(full_trace_id_hex.to_i(16))
        expect(active_trace.baggage['userId']).to eq('alice')
      end

      it 'replaces stale trace_context with the new root span when no event or X-Ray context is present' do
        allow(Datadog::Lambda::AppSec).to receive(:on_finish).and_return(nil)
        Datadog::Trace.trace_context = {
          trace_id: '123',
          parent_id: '456',
          sample_mode: 1,
          source: Datadog::Trace::SOURCE_EVENT
        }

        listener.on_start(event: {}, request_context: ctx, cold_start: false)

        span = listener.instance_variable_get(:@trace)
        active_trace = Datadog::Tracing.active_trace
        expected_trace_id = Datadog::Tracing::Utils::TraceId.to_low_order(span.trace_id).to_s
        expect(Datadog::Trace.trace_context).to eq(
          trace_id: expected_trace_id,
          parent_id: span.id.to_s,
          sample_mode: nil
        )
        expect(Datadog::Trace.trace_context).not_to have_key(:source)

        context = Datadog::Lambda.trace_context
        expect(context[:trace_id]).to eq(expected_trace_id)
        expect(context[:parent_id]).to eq(span.id.to_s)
        expect(context[:sample_mode]).to eq(active_trace.sampling_priority)
        expect(context).not_to have_key(:source)

        listener.on_end(response: { ok: true }, request_context: ctx)

        expect(Datadog::Trace.trace_context[:sample_mode]).to eq(active_trace.sampling_priority)
      end

      context 'when merge_xray_traces is true' do
        let(:merge_xray_traces) { true }

        it 'falls back to X-Ray when event has no extractable trace headers' do
          ENV[Datadog::Trace::XRAY_ENV_VAR] = xray_header
          expect(Datadog::Trace).not_to receive(:add_trace_context_to_xray)

          listener.on_start(event: {}, request_context: ctx, cold_start: false)

          span = listener.instance_variable_get(:@trace)
          expect(span.trace_id).to eq(4_110_911_582_297_405_557)
          expect(span.parent_id).to eq(797_643_193_680_388_254)
          expect(span.get_tag('_dd.parent_source')).to eq(Datadog::Trace::SOURCE_XRAY)
          expect(Datadog::Lambda.trace_context).to eq(
            trace_id: '4110911582297405557',
            parent_id: '797643193680388254',
            sample_mode: Datadog::Trace::SAMPLE_MODE_USER_KEEP,
            source: Datadog::Trace::SOURCE_XRAY
          )
        end

        it 'preserves a baggage-only event digest instead of replacing it with X-Ray' do
          ENV[Datadog::Trace::XRAY_ENV_VAR] = xray_header
          baggage_event = { 'headers' => { 'baggage' => 'userId=alice' } }
          expect(Datadog::Trace).not_to receive(:add_trace_context_to_xray)

          listener.on_start(event: baggage_event, request_context: ctx, cold_start: false)

          span = listener.instance_variable_get(:@trace)
          active_trace = Datadog::Tracing.active_trace
          expected_trace_id = Datadog::Tracing::Utils::TraceId.to_low_order(span.trace_id).to_s
          expect(span.trace_id).not_to eq(4_110_911_582_297_405_557)
          expect(span.get_tag('_dd.parent_source')).to be_nil
          expect(active_trace.baggage['userId']).to eq('alice')
          expect(Datadog::Trace.trace_context).to eq(
            trace_id: expected_trace_id,
            parent_id: span.id.to_s,
            sample_mode: nil
          )
          expect(Datadog::Trace.trace_context).not_to have_key(:source)

          context = Datadog::Lambda.trace_context
          expect(context[:trace_id]).to eq(expected_trace_id)
          expect(context[:parent_id]).to eq(span.id.to_s)
          expect(context[:sample_mode]).to eq(active_trace.sampling_priority)
          expect(context).not_to have_key(:source)
        end
      end
    end
  end

  describe '#with_appsec' do
    context 'when a request-phase override is present' do
      before { listener.instance_variable_set(:@response_override, {'statusCode' => 403}) }

      it { expect(listener.with_appsec { 'handler' }).to eq({'statusCode' => 403}) }

      it 'does not run the handler' do
        expect { |b| listener.with_appsec(&b) }.not_to yield_control
      end
    end

    context 'when no override is present' do
      before { allow(Datadog::Lambda::AppSec).to receive(:catch_interrupt) { |&blk| blk.call } }

      it { expect(listener.with_appsec { 'handler' }).to eq('handler') }
    end
  end
end
