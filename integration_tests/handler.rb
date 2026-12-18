# frozen_string_literal: true

# Runs under datadog/lambda/handler.Datadog::Lambda::Handler.handle without any
# Datadog code. The file and method names match the wrapper's to check that
# they don't collide.
require 'aws-sdk-s3'

def handler(event:, **)
  Aws::S3::Client.new(stub_responses: true).list_buckets
  { 'message' => 'hello, dog!', 'eventKeys' => event.keys.sort }
end
