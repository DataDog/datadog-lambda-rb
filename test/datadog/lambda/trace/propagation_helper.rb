# frozen_string_literal: true

PROPAGATION_ENV_KEYS = %w[
  DD_TRACE_PROPAGATION_STYLE
  DD_TRACE_PROPAGATION_STYLE_INJECT
  DD_TRACE_PROPAGATION_STYLE_EXTRACT
  DD_TRACE_PROPAGATION_BEHAVIOR_EXTRACT
  DD_TRACE_PROPAGATION_EXTRACT_FIRST
].freeze

RSpec.shared_context 'isolated propagation env' do |scope = :each|
  def reconfigure_propagation
    Datadog.configuration.tracing.reset!
    Datadog.configure {}
  end

  def save_and_clear_propagation_env
    saved = PROPAGATION_ENV_KEYS.to_h { |k| [k, ENV[k]] }
    PROPAGATION_ENV_KEYS.each { |k| ENV.delete(k) }
    reconfigure_propagation
    saved
  end

  def restore_propagation_env(saved)
    saved&.each { |k, v| ENV[k] = v }
    reconfigure_propagation
  end

  if scope == :all
    before(:all) { @saved_propagation_env = save_and_clear_propagation_env }
    after(:all) { restore_propagation_env(@saved_propagation_env) }
  else
    around(:each) do |example|
      saved = save_and_clear_propagation_env
      example.run
    ensure
      restore_propagation_env(saved)
    end
  end
end
