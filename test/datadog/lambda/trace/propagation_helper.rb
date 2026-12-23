# frozen_string_literal: true

RSpec.shared_context 'isolated propagation env' do
  def reconfigure_propagation
    Datadog.configuration.tracing.reset!
    Datadog.configure {}
  end

  around(:each) do |example|
    env_keys = %w[
      DD_TRACE_PROPAGATION_STYLE
      DD_TRACE_PROPAGATION_STYLE_INJECT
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
end
