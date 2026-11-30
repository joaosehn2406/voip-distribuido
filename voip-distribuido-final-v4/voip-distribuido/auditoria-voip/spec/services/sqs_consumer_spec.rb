require "rails_helper"
require "aws-sdk-sqs"
require "stringio"

RSpec.describe SqsConsumer do
  let(:client) { Aws::SQS::Client.new(stub_responses: true, region: "us-east-1") }
  let(:queue_url) { "http://localhost:4566/000000000000/calls" }
  let(:consumer) { described_class.new(client: client, queue_url: queue_url, logger: Logger.new(StringIO.new)) }
  let(:body) { File.read(Rails.root.join("contracts/call.completed.v1.example.json")) }
  let(:message) { Aws::SQS::Types::Message.new(message_id: "sqs-id", receipt_handle: "receipt", body: body) }

  it "deletes only after a successful upsert, including equivalent redelivery" do
    2.times { consumer.process(message) }
    expect(DynamoTestTable.count).to eq(1)
    expect(DynamoTestTable.messages("call-20261120-001").size).to eq(1)
    expect(client.api_requests.count { |r| r[:operation_name] == :delete_message }).to eq(2)
  end

  it "leaves invalid messages and processing failures in the queue" do
    message.body = "invalid"
    consumer.process(message)
    message.body = body
    allow(CallCompletedProcessor).to receive(:call).and_raise(Aws::DynamoDB::Errors::ServiceUnavailable.new(nil, "down"))
    consumer.process(message)
    expect(client.api_requests).to be_empty
    expect(DynamoTestTable.count).to eq(0)
  end

  it "keeps the stored effect when deletion fails and accepts redelivery" do
    client.stub_responses(:delete_message, ["ServiceUnavailable", {}])
    consumer.process(message)
    consumer.process(message)
    expect(DynamoTestTable.count).to eq(1)
    expect(DynamoTestTable.messages("call-20261120-001").size).to eq(1)
    expect(client.api_requests.count { |r| r[:operation_name] == :delete_message }).to eq(2)
  end

  it "retries receiving after failures and resets the backoff after success" do
    random = instance_double(Random)
    allow(random).to receive(:rand).and_return(0.0)
    worker = described_class.new(client: client, queue_url: queue_url, logger: Logger.new(StringIO.new), random: random)
    client.stub_responses(:receive_message, ["ServiceUnavailable", "ServiceUnavailable", {}, lambda { |_context| worker.stop; {} }])
    worker.run
    expect(client.api_requests.count { |r| r[:operation_name] == :receive_message }).to eq(4)
    expect(random).to have_received(:rand).twice
  end

  it "applies the effect before the demo delay and confirms only after it" do
    worker = described_class.new(client: client, queue_url: queue_url, logger: Logger.new(StringIO.new), demo_delay: 1)
    allow(worker).to receive(:sleep) { expect(client.api_requests).to be_empty }
    worker.process(message)
    expect(worker).to have_received(:sleep).with(1)
    expect(DynamoTestTable.count).to eq(1)
    expect(client.api_requests.map { |r| r[:operation_name] }).to eq([:delete_message])
  end

  it "accepts the envelope wrapped in an SNS notification (subscription without raw delivery)" do
    wrapped = JSON.generate("Type" => "Notification", "MessageId" => "sns-1", "TopicArn" => "arn:aws:sns:us-east-1:000000000000:t",
      "Message" => body)
    message.body = wrapped
    consumer.process(message)
    expect(DynamoTestTable.count).to eq(1)
    expect(client.api_requests.map { |r| r[:operation_name] }).to eq([:delete_message])
  end
end
