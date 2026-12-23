# frozen_string_literal: true

#
# Unless explicitly stated otherwise all files in this repository are licensed
# under the Apache License Version 2.0.
#
# This product includes software developed at Datadog (https://www.datadoghq.com/).
# Copyright 2019 Datadog, Inc.
#

require 'datadog/lambda/trace/context'
require 'datadog/lambda/trace/patch_http'
require 'datadog/lambda/trace/ddtrace'
require 'datadog/lambda/appsec'

module Datadog
  module Trace
    # TraceListener tracks tracing context information
    class Listener
      # AppSec blocking response that replaces the handler result.
      # Set during either on_start or on_end when WAF decides to block.
      attr_reader :response_override

      @trace = nil
      def initialize(handler_name:, function_name:, patch_http:,
                     merge_xray_traces:)
        @handler_name = handler_name
        @function_name = function_name
        @merge_xray_traces = merge_xray_traces

        Datadog::Trace.patch_http if patch_http
      end

      def on_start(event:, request_context:, cold_start:)
        Datadog::Trace.trace_context = nil
        options = build_span_options(request_context:, cold_start:)
        if Datadog::Utils.extension_running?
          start_extension_trace(event:, request_context:, options:)
        else
          start_forwarder_trace(event:, options:)
        end
        Datadog::Utils.logger.debug "extracted trace context #{Datadog::Trace.trace_context}"
        @response_override = Datadog::Lambda::AppSec.on_start(
          event, trace: Datadog::Tracing.active_trace, span: @trace, cold_start:
        )
      end

      def with_appsec(&block)
        @response_override || Datadog::Lambda::AppSec.catch_interrupt(&block)
      end

      def on_end(response:, request_context:)
        if (override = Datadog::Lambda::AppSec.on_finish(response))
          @response_override = override
        end

        active_trace = Datadog::Tracing.active_trace
        Datadog::Utils.send_end_invocation_request(response:, span_id: @trace.id, request_context:)
        @trace&.finish
        return unless active_trace

        sample_mode = Datadog::Trace.resolve_active_sample_mode(Datadog::Trace.trace_context, trace: active_trace)
        Datadog::Trace.trace_context[:sample_mode] = sample_mode unless sample_mode.nil?
      end

      private

      def build_span_options(request_context:, cold_start:)
        options = get_option_tags(request_context:, cold_start:)
        options[:resource] = 'dd-tracer-serverless-span'
        options[:service] = 'aws.lambda'
        options[:type] = 'serverless'
        options
      end

      def start_extension_trace(event:, request_context:, options:)
        extension_digest = Datadog::Utils.send_start_invocation_request(event:, request_context:)
        trace_digest = extension_digest
        # Extension does not report parent source; only X-Ray fallback sets _dd.parent_source.
        source = nil
        if trace_digest.nil? && @merge_xray_traces
          trace_digest, xray_context = extract_xray_fallback(options)
          source = xray_context[:source] if xray_context
        end
        options[:continue_from] = trace_digest if trace_digest
        @trace = Datadog::Tracing.trace('aws.lambda', **options)
        send_extension_xray_metadata(extension_digest) if extension_digest
        Datadog::Trace.trace_context = Datadog::Trace.trace_context_from_span(@trace, trace_digest:, source:)
      end

      def start_forwarder_trace(event:, options:)
        trace_digest = Datadog::Trace.extract_trace_digest_from_event(event)
        trace_context = Datadog::Trace.trace_context_from_digest(trace_digest, source: SOURCE_EVENT)
        if trace_context
          options[:tags]['_dd.parent_source'] = SOURCE_EVENT
          Datadog::Trace.add_trace_context_to_xray_safely(trace_context)
        # Only fall back to X-Ray when there is no event digest so baggage-only or restart digests are preserved
        elsif @merge_xray_traces && trace_digest.nil?
          trace_digest, trace_context = extract_xray_fallback(options)
        end
        options[:continue_from] = trace_digest if trace_digest
        @trace = Datadog::Tracing.trace('aws.lambda', **options)
        # Forwarder mode keeps the upstream parent_id when extracted, otherwise falls back to the aws.lambda span
        Datadog::Trace.trace_context = trace_context || Datadog::Trace.trace_context_from_span(@trace, trace_digest:)
      end

      def extract_xray_fallback(options)
        xray_context = Datadog::Trace.read_trace_context_from_xray
        return [nil, nil] if xray_context.nil?

        options[:tags]['_dd.parent_source'] = SOURCE_XRAY
        [Datadog::Trace.trace_digest_from_context(xray_context), xray_context]
      end

      def send_extension_xray_metadata(extension_digest)
        parent_id = extension_digest.span_id&.to_s || @trace&.id&.to_s
        context = Datadog::Trace.trace_context_from_digest(extension_digest, parent_id:)
        Datadog::Trace.add_trace_context_to_xray_safely(context)
      end

      def get_option_tags(request_context:, cold_start:)
        function_arn = request_context.invoked_function_arn.to_s.downcase
        tk = function_arn.split(':')
        function_arn = tk.length > 7 ? tk[0, 7].join(':') : function_arn
        function_version = tk.length > 7 ? tk[7] : '$LATEST'
        function_name = request_context.function_name
        {
          tags: {
            cold_start:,
            function_arn:,
            function_version:,
            request_id: request_context.aws_request_id,
            functionname: function_name.nil? || function_name.empty? ? nil : function_name.downcase,
            resource_names: function_name
          }
        }
      end
    end
  end
end
