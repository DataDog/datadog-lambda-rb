# frozen_string_literal: true

# Runs under datadog/lambda/handler.Datadog::Lambda::Handler.handle without any
# Datadog code. The file and method names match the wrapper's to check that
# they don't collide.
def handler(event:, context:)
  { 'message' => 'hello, dog!', 'eventKeys' => event.keys.sort }
end
