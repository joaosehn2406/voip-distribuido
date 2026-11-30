require_relative "local_sqs_support"

client, endpoint = LocalSqs.client_and_endpoint
name = ENV.fetch("SQS_QUEUE_NAME", "chamadas-encerradas")
abort "Invalid queue name" unless /\A[a-zA-Z0-9_-]{1,76}\z/.match?(name)

queue_url = ->(queue_name) { "#{endpoint}/000000000000/#{queue_name}" }
case ARGV.fetch(0, "")
when "setup"
  max_receives = Integer(ENV.fetch("SQS_MAX_RECEIVE_COUNT", "5"), 10)
  visibility = Integer(ENV.fetch("SQS_VISIBILITY_TIMEOUT", "120"), 10)
  abort "SQS_MAX_RECEIVE_COUNT must be between 1 and 1000" unless (1..1000).cover?(max_receives)
  abort "SQS_VISIBILITY_TIMEOUT must be between 1 and 43200" unless (1..43_200).cover?(visibility)
  dlq = "#{name}-dlq"
  client.create_queue(queue_name: dlq)
  arn = client.get_queue_attributes(queue_url: queue_url.call(dlq), attribute_names: ["QueueArn"]).attributes.fetch("QueueArn")
  attributes = { "VisibilityTimeout" => visibility.to_s, "ReceiveMessageWaitTimeSeconds" => "20",
    "RedrivePolicy" => JSON.generate(deadLetterTargetArn: arn, maxReceiveCount: max_receives.to_s) }
  begin
    client.create_queue(queue_name: name)
  rescue Aws::SQS::Errors::QueueNameExists
  end
  client.set_queue_attributes(queue_url: queue_url.call(name), attributes: attributes)
  puts "Local queues ready: #{name}, #{dlq}"
when "publish"
  path = ARGV[1] || "contracts/call.completed.v1.example.json"
  client.send_message(queue_url: queue_url.call(name), message_body: File.read(path))
  puts "Example published to #{name}"
else
  abort "Usage: ruby scripts/local_sqs.rb setup|publish [example.json]"
end
