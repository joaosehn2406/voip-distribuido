require "rails_helper"
require "json"

RSpec.describe CallCompletedProcessor do
  let(:message) { JSON.parse(File.read(Rails.root.join("contracts/call.completed.v1.example.json"))) }
  let(:call_id) { message["payload"]["callId"] }

  it "upserts one call item and accepts an equivalent redelivery" do
    expect(described_class.call(message)).to eq(:processed)
    reordered = JSON.parse(JSON.generate(message.reverse_each.to_h))
    reordered["occurredAt"] = "2026-11-20T11:35:00-03:00"
    expect(described_class.call(reordered)).to eq(:duplicate)
    expect(DynamoTestTable.count).to eq(1)
    expect(DynamoTestTable.messages(call_id)).to eq([message["messageId"]])
    expect(DynamoTestTable.inbox_items.size).to eq(1)
    stored = CallRepository.new.find(call_id)
    expect([stored.caller, stored.callee, stored.status, stored.duration_seconds]).to eq(%w[1001 1002 answered] + [285])
    expect(stored.answered_at).to eq(Time.utc(2026, 11, 20, 14, 30, 15))
  end

  it "accepts a new message for the same call only when its data matches" do
    described_class.call(message)
    other = message.deep_dup
    other["messageId"] = SecureRandom.uuid
    expect(described_class.call(other)).to eq(:processed)
    other["messageId"] = SecureRandom.uuid
    other["payload"]["caller"] = "changed"
    expect { described_class.call(other) }.to raise_error(described_class::Conflict)
    expect(DynamoTestTable.count).to eq(1)
    expect(DynamoTestTable.messages(call_id).size).to eq(2)
    expect(CallRepository.new.find(call_id).caller).to eq("1001")
  end

  it "rejects a reused message ID with a different envelope" do
    described_class.call(message)
    message["correlationId"] = SecureRandom.uuid
    expect { described_class.call(message) }.to raise_error(described_class::Conflict)
    expect(DynamoTestTable.messages(call_id).size).to eq(1)
  end

  it "treats message IDs case-insensitively, like the UUID they are" do
    described_class.call(message)
    message["messageId"] = message["messageId"].upcase
    expect(described_class.call(message)).to eq(:duplicate)
  end

  it "rejects invalid envelopes, payloads and temporal order without persisting" do
    variants = []
    variants << "{"
    variants << message.merge("extra" => true)
    variants << message.merge("messageId" => "invalid")
    variants << message.merge("version" => 1.0)
    variants << message.deep_dup.tap { |m| m["payload"]["answeredAt"] = nil }
    variants << message.deep_dup.tap { |m| m["payload"]["endedAt"] = "2026-02-30T14:29:00Z" }
    variants << message.deep_dup.tap { |m| m["payload"]["endedAt"] = "2026-11-20T14:29:00Z" }
    variants << message.deep_dup.tap { |m| m["occurredAt"] = "2026-11-20T14:34:00Z" }
    variants << message.deep_dup.tap { |m| m["payload"]["status"] = "missed" }
    variants.each { |invalid| expect { described_class.call(invalid) }.to raise_error(described_class::InvalidMessage) }
    expect(DynamoTestTable.count).to eq(0)
  end

  it "is atomic (R1): a failed write leaves neither the effect nor the message ID, and redelivery completes" do
    client = CallRepository.build_client
    calls = 0
    allow(client).to receive(:transact_write_items).and_wrap_original do |original, **args|
      calls += 1
      raise Aws::DynamoDB::Errors::InternalServerError.new(nil, "simulated failure") if calls == 1
      original.call(**args)
    end
    repository = CallRepository.new(client: client)
    expect { described_class.call(message, repository: repository) }.to raise_error(Aws::DynamoDB::Errors::InternalServerError)
    expect(DynamoTestTable.count).to eq(0)
    expect(DynamoTestTable.inbox_items).to be_empty

    expect(described_class.call(message, repository: repository)).to eq(:processed)
    expect(DynamoTestTable.count).to eq(1)
    expect(DynamoTestTable.messages(call_id).size).to eq(1)
    expect(DynamoTestTable.inbox_items.size).to eq(1)
  end

  it "detects a message ID reused for another call (the inbox is global, not per call)" do
    described_class.call(message)
    other = message.deep_dup
    other["payload"]["callId"] = "call-outra"
    expect { described_class.call(other) }.to raise_error(described_class::Conflict)
    expect(CallRepository.new.find("call-outra")).to be_nil
    expect(DynamoTestTable.count).to eq(1)
  end

  it "does not touch the stored item (not even updated_at) on a duplicate" do
    described_class.call(message)
    before = DynamoTestTable.client.get_item(table_name: DynamoTestTable.name, key: { "call_id" => call_id }, consistent_read: true).item
    sleep 0.01
    expect(described_class.call(message)).to eq(:duplicate)
    after = DynamoTestTable.client.get_item(table_name: DynamoTestTable.name, key: { "call_id" => call_id }, consistent_read: true).item
    expect(after).to eq(before)
  end

  it "rejects a callId longer than the query API accepts (1024 bytes)" do
    message["payload"]["callId"] = "c" * 1025
    expect { described_class.call(message) }.to raise_error(described_class::InvalidMessage, /callId/)
    message["payload"]["callId"] = "c" * 1024
    expect(described_class.call(message)).to eq(:processed)
    expect(CallRepository.new.find("c" * 1024)).not_to be_nil
  end

  it "leaves the item untouched when DynamoDB is unreachable" do
    unreachable = CallRepository.new(client: CallRepository.build_client(endpoint: "http://127.0.0.1:1", retry_limit: 0))
    expect { described_class.call(message, repository: unreachable) }.to raise_error(Seahorse::Client::NetworkingError)
    expect(DynamoTestTable.count).to eq(0)
    expect(DynamoTestTable.inbox_items).to be_empty
  end
end

RSpec.describe "concurrent call processing" do
  it "resolves races for the same message and for distinct messages of the same call" do
    base = JSON.parse(File.read(Rails.root.join("contracts/call.completed.v1.example.json")))
    messages = Array.new(2) { base.deep_dup } + Array.new(2) { base.deep_dup.tap { |m| m["messageId"] = SecureRandom.uuid } }
    ready = Queue.new
    start = Queue.new
    threads = messages.map do |message|
      Thread.new do
        ready << true
        start.pop
        CallCompletedProcessor.call(message)
      end
    end
    messages.size.times { ready.pop }
    messages.size.times { start << true }
    results = threads.map(&:value)
    expect(results.count(:processed)).to eq(3)
    expect(results.count(:duplicate)).to eq(1)
    expect(DynamoTestTable.count).to eq(1)
    expect(DynamoTestTable.messages(base["payload"]["callId"]).size).to eq(3)
    expect(DynamoTestTable.inbox_items.size).to eq(3)
  end
end
