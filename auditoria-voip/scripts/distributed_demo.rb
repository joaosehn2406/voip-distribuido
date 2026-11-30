require_relative "local_sqs_support"
require "securerandom"
require "timeout"

client, endpoint = LocalSqs.client_and_endpoint
LocalAws.endpoint!("DYNAMODB_ENDPOINT")
repository = CallRepository.new
token = SecureRandom.hex(8)
name = "auditoria-demo-#{token}"
dlq = "#{name}-dlq"
url = ->(n) { "#{endpoint}/000000000000/#{n}" }
queue = url.call(name)
body = JSON.parse(File.read(Rails.root.join("contracts/call.completed.v1.example.json")))
call_ids = []
make_body = lambda do
  event = Marshal.load(Marshal.dump(body))
  event["messageId"] = SecureRandom.uuid
  event["payload"]["callId"] = "demo-#{token}-#{SecureRandom.hex(4)}"
  call_ids << event["payload"]["callId"]
  JSON.generate(event)
end
receive = -> { client.receive_message(queue_url: queue, wait_time_seconds: 1, visibility_timeout: 2).messages.first }
publish = ->(value) { client.send_message(queue_url: queue, message_body: value) }
consumer = -> { SqsConsumer.new(client: client, queue_url: queue, logger: Logger.new($stdout), visibility_timeout: 2) }
wait_for = lambda do |&block|
  Timeout.timeout(45) { loop { result = block.call; break result if result; sleep 0.2 } }
end
item = ->(event) { repository.client.get_item(table_name: repository.table_name, key: { "call_id" => JSON.parse(event)["payload"]["callId"] }).item }
messages_of = ->(event) { item.call(event)&.fetch("message_ids", [])&.to_a || [] }
one_call_one_message = ->(event) { item.call(event) && messages_of.call(event) == [JSON.parse(event)["messageId"]] }

begin
  client.create_queue(queue_name: dlq)
  arn = client.get_queue_attributes(queue_url: url.call(dlq), attribute_names: ["QueueArn"]).attributes.fetch("QueueArn")
  client.create_queue(queue_name: name, attributes: { "VisibilityTimeout" => "2", "RedrivePolicy" => JSON.generate(deadLetterTargetArn: arn, maxReceiveCount: "2") })

  # F2: o processo morre depois do upsert e antes de apagar a mensagem. O efeito fica no DynamoDB,
  # a mensagem volta para a fila e a reentrega é reconhecida como duplicada (uma chamada só).
  event = make_body.call
  publish.call(event)
  message = wait_for.call { receive.call }
  reader, writer = IO.pipe
  pid = fork do
    reader.close
    Seahorse::Client::NetHttp::ConnectionPool.pools.each(&:empty!) # conexões do processo pai
    CallRepository.class_eval do
      alias_method :demo_original_upsert, :upsert
      define_method(:upsert) do |*args, **kwargs|
        demo_original_upsert(*args, **kwargs).tap { writer.write("upserted"); writer.flush; sleep 60 }
      end
    end
    consumer.call.process(message)
    exit! 1
  end
  writer.close
  Timeout.timeout(20) { raise "worker failed before upsert" unless reader.read(8) == "upserted" }
  Process.kill("KILL", pid)
  Process.wait(pid)
  raise "upsert did not survive the process" unless one_call_one_message.call(event)
  consumer.call.process(wait_for.call { receive.call })
  raise "F2 failed" unless one_call_one_message.call(event)
  puts "F2: process killed after upsert and before delete; redelivery recognized as duplicate: OK"

  event = make_body.call
  5.times { publish.call(event) }
  5.times { consumer.call.process(wait_for.call { receive.call }) }
  raise "F3 failed" unless one_call_one_message.call(event)
  puts "F3: five publications, one call and one processed message: OK"

  event = make_body.call
  publish.call(event)
  message = wait_for.call { receive.call }
  broken_client = Object.new
  def broken_client.delete_message(**); raise IOError, "simulated delete failure"; end
  SqsConsumer.new(client: broken_client, queue_url: queue, logger: Logger.new($stdout)).process(message)
  consumer.call.process(wait_for.call { receive.call })
  raise "delete recovery failed" unless one_call_one_message.call(event)
  puts "Delete failure after upsert and redelivery: OK"

  # DynamoDB fora do ar: a mensagem fica na fila e entra na reentrega
  event = make_body.call
  publish.call(event)
  message = wait_for.call { receive.call }
  unreachable = CallRepository.new(client: CallRepository.build_client(endpoint: "http://127.0.0.1:1", retry_limit: 0))
  SqsConsumer.new(client: client, queue_url: queue, logger: Logger.new($stdout), visibility_timeout: 2,
    processor: ->(value) { CallCompletedProcessor.call(value, repository: unreachable) }).process(message)
  raise "storage failure created a call" if item.call(event)
  consumer.call.process(wait_for.call { receive.call })
  raise "storage recovery failed" unless one_call_one_message.call(event)
  puts "DynamoDB connection failure and redelivery: OK"

  conflict = JSON.parse(event)
  conflict["payload"]["caller"] = "conflict"
  ["invalid JSON", JSON.generate(conflict)].each do |invalid|
    publish.call(invalid)
    2.times { consumer.call.process(wait_for.call { receive.call }); sleep 2.2 }
    wait_for.call do
      receive.call
      client.receive_message(queue_url: url.call(dlq), wait_time_seconds: 1).messages.first
    end
  end
  raise "conflict changed the stored call" unless repository.find(conflict["payload"]["callId"]).caller == body["payload"]["caller"]
  puts "F4: invalid and conflicting messages reached DLQ: OK"

  events = Array.new(12) { make_body.call }
  events.each { |value| 2.times { publish.call(value) } }
  workers = 3.times.map do
    Process.spawn("bundle", "exec", "rails", "runner", "scripts/demo_worker.rb", name)
  end
  workers.each { |worker| _, status = Process.wait2(worker); raise "worker failed" unless status.success? }
  events.each { |value| raise "F8 failed" unless one_call_one_message.call(value) }
  puts "F8: three consumers, 24 deliveries, 12 calls and 12 processed messages: OK"
ensure
  call_ids.each do |call_id|
    repository.client.delete_item(table_name: repository.table_name, key: { "call_id" => call_id })
  rescue Aws::DynamoDB::Errors::ServiceError
    warn "Could not remove demo call #{call_id}"
  end
  [name, dlq].each do |n|
    begin
      client.delete_queue(queue_url: url.call(n))
    rescue Aws::SQS::Errors::ServiceError
      warn "Could not remove temporary queue #{n}"
    end
  end
end
