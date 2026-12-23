# frozen_string_literal: true

#
# Unless explicitly stated otherwise all files in this repository are licensed
# under the Apache License Version 2.0.
#
# This product includes software developed at Datadog (https://www.datadoghq.com/).
# Copyright 2019 Datadog, Inc.
#

require 'datadog/lambda/trace/constants'
require 'datadog/lambda/trace/ddtrace'
require 'datadog/lambda/trace/xray'
require 'datadog/lambda/utils/logger'

module Datadog
  # Trace contains utilities related to reading/writing trace context from
  # lambda events/X-Ray
  module Trace
    class << self
      def extract_trace_context(event, merge_xray_traces)
        context = read_trace_context_from_event(event)
        unless context.nil?
          add_trace_context_to_xray_safely(context)
          return context
        end
        return nil unless merge_xray_traces

        read_trace_context_from_xray
      end

      def read_trace_context_from_event(event)
        trace_context_from_digest(extract_trace_digest_from_event(event), source: SOURCE_EVENT)
      end

      def extract_trace_digest_from_event(event)
        return nil unless headers?(event) && defined?(Datadog::Tracing::Contrib::HTTP)

        headers = event['headers'].transform_keys { |key| key.to_s.downcase }
        extract_headers_digest(headers)
      rescue StandardError => e
        Datadog::Utils.logger.debug("couldn't extract trace context from event #{e}")
        nil
      end

      # sample_mode may be nil: dd-trace-rb continues Datadog traces with trace and parent IDs
      # even when x-datadog-sampling-priority is absent (previously rejected).
      def trace_context_from_digest(digest, source: nil, parent_id: nil)
        return nil if digest.nil? || digest.trace_id.nil?

        context = {
          trace_id: low_order_trace_id(digest.trace_id),
          parent_id: parent_id || digest.span_id&.to_s,
          sample_mode: digest.trace_sampling_priority
        }
        context[:source] = source unless source.nil?
        context
      end

      def trace_digest_from_context(context)
        return nil if context.nil? || !defined?(Datadog::Tracing::TraceDigest)

        Datadog::Tracing::TraceDigest.new(
          trace_id: context[:trace_id].to_i,
          span_id: context[:parent_id]&.to_i,
          trace_sampling_priority: context[:sample_mode]
        )
      end

      def trace_context_from_span(span, trace_digest: nil, source: nil)
        return nil if span.nil?

        active_trace = Datadog::Tracing.active_trace
        context = {
          trace_id: low_order_trace_id(span.trace_id),
          parent_id: span.id.to_s,
          sample_mode: active_trace&.sampling_priority || trace_digest&.trace_sampling_priority
        }
        context[:source] = source unless source.nil?
        context
      end

      def add_trace_context_to_xray_safely(context)
        return if context.nil?

        add_trace_context_to_xray(context)
      rescue StandardError => e
        Datadog::Utils.logger.debug("couldn't add metadata to xray #{e}")
      end

      def resolve_active_sample_mode(trace_context, propagate: false, trace: nil)
        trace ||= Datadog::Tracing.active_trace if defined?(Datadog::Tracing)
        return nil unless matching_trace?(trace_context, trace)

        priority = trace.sampling_priority
        return priority unless priority.nil?

        propagate ? trace.to_digest&.trace_sampling_priority : nil
      end

      def headers?(event)
        event.is_a?(Hash) && event.key?('headers') &&
          event['headers'].is_a?(Hash)
      end

      private

      def extract_headers_digest(headers)
        Datadog::Tracing::Contrib::HTTP.extract(headers)
      rescue RuntimeError => e
        raise unless e.message.include?('Datadog.configure')

        build_http_propagator.extract(headers)
      end

      def build_http_propagator
        tracing = Datadog.configuration.tracing
        # Evaluate propagation_style first to match Contrib::HTTP's registration hook
        tracing.propagation_style if tracing.respond_to?(:propagation_style)

        propagator_class = Datadog::Tracing::Contrib::HTTP::Distributed::Propagation
        params = propagator_class.instance_method(:initialize).parameters
        kwargs = params.each_with_object({}) do |(type, name), acc|
          next unless %i[key keyreq].include?(type) && tracing.respond_to?(name)

          acc[name] = tracing.public_send(name)
        end
        propagator_class.new(**kwargs)
      end

      def matching_trace?(trace_context, trace)
        return false unless trace_context.is_a?(Hash) && trace_context[:trace_id] && trace&.id

        low_order_trace_id(trace.id) == trace_context[:trace_id].to_s
      end

      def low_order_trace_id(trace_id)
        if defined?(Datadog::Tracing::Utils::TraceId)
          Datadog::Tracing::Utils::TraceId.to_low_order(trace_id).to_s
        else
          (trace_id & 0xffffffffffffffff).to_s
        end
      end
    end
  end
end
