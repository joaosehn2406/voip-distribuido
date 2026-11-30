require "rails_helper"
require "bigdecimal"

RSpec.describe Call do
  let(:call) do
    described_class.new(call_id: "call-1", caller: "1001", callee: "1002",
      started_at: Time.iso8601("2026-11-20T11:30:00-03:00"), answered_at: Time.utc(2026, 11, 20, 14, 30, 15),
      ended_at: Time.utc(2026, 11, 20, 14, 35), duration_seconds: 285, status: "answered")
  end

  it "stores timestamps as sortable UTC text with microseconds" do
    expect(call.to_item).to eq("call_id" => "call-1", "caller" => "1001", "callee" => "1002",
      "started_at" => "2026-11-20T14:30:00.000000Z", "answered_at" => "2026-11-20T14:30:15.000000Z",
      "ended_at" => "2026-11-20T14:35:00.000000Z", "duration_seconds" => 285, "status" => "answered")
  end

  it "omits the answer of unanswered calls and reads items back" do
    missed = described_class.new(call_id: "call-2", caller: "1001", callee: "1002", started_at: call.started_at,
      ended_at: call.ended_at, duration_seconds: 0, status: "missed")
    expect(missed.to_item).not_to have_key("answered_at")

    item = call.to_item.merge("duration_seconds" => BigDecimal("285"), "created_at" => "2026-11-20T14:35:01.000000Z",
      "call_fingerprint" => "ignored", "messages" => {})
    read = described_class.from_item(item)
    expect(read.duration_seconds).to eq(285)
    expect(read.started_at).to eq(Time.utc(2026, 11, 20, 14, 30))
    expect(read.created_at).to eq(Time.utc(2026, 11, 20, 14, 35, 1))
    expect(read.updated_at).to be_nil
  end

  it "rejects unknown attributes" do
    expect { described_class.new(id: 1) }.to raise_error(ArgumentError)
  end
end
