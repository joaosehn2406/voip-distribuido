require "rails_helper"

RSpec.describe "Calls API", type: :request do
  let(:body) { JSON.parse(response.body) }
  let(:example_event) { JSON.parse(File.read(Rails.root.join("contracts/call.completed.v1.example.json"))) }

  def create_call(id, caller, callee, status, started_at)
    call = Call.new(call_id: id, caller: caller, callee: callee, status: status,
      started_at: started_at, ended_at: started_at + 60, answered_at: status == "answered" ? started_at : nil,
      duration_seconds: status == "answered" ? 60 : 0)
    CallRepository.new.upsert(call, call_fingerprint: id, message_id: SecureRandom.uuid, envelope_fingerprint: id)
  end

  it "lists filtered calls with stable pagination and UTC timestamps" do
    start = Time.iso8601("2026-11-20T10:00:00Z")
    create_call("a", "1001", "1002", "answered", start)
    create_call("b", "1001", "1002", "answered", start + 60)
    create_call("c", "1001", "1003", "missed", start + 120)
    get "/api/v1/calls", params: { caller: "1001", callee: "1002", status: "answered", started_at_from: "2026-11-20T07:00:00-03:00", started_at_to: "2026-11-20T10:01:00Z", page: 2, per_page: 1 }
    expect(response).to have_http_status(:ok)
    expect(body["data"].map { |call| call["call_id"] }).to eq(["a"])
    expect(body["data"].first["started_at"]).to eq("2026-11-20T10:00:00.000000Z")
    expect(body["pagination"]).to eq("page" => 2, "per_page" => 1, "total" => 2, "total_pages" => 2)
  end

  it "orders by start descending with the call ID as tie-breaker and pages past the end" do
    start = Time.iso8601("2026-11-20T10:00:00Z")
    create_call("x", "1001", "1002", "missed", start)
    create_call("y", "1001", "1002", "missed", start)
    create_call("z", "1001", "1002", "missed", start + 1)
    get "/api/v1/calls"
    expect(body["data"].map { |call| call["call_id"] }).to eq(%w[z y x])
    expect(body["data"].first["created_at"]).to match(/\A\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{6}Z\z/)
    get "/api/v1/calls", params: { page: 3, per_page: 2 }
    past_end = JSON.parse(response.body)
    expect(past_end["data"]).to eq([])
    expect(past_end["pagination"]).to eq("page" => 3, "per_page" => 2, "total" => 3, "total_pages" => 2)
  end

  it "returns a processed queue message by its contract call ID" do
    client = Aws::SQS::Client.new(stub_responses: true, region: "us-east-1")
    message = Aws::SQS::Types::Message.new(message_id: "sqs-id", receipt_handle: "receipt", body: example_event.to_json)
    SqsConsumer.new(client: client, queue_url: "http://localhost/queue", logger: Logger.new(StringIO.new)).process(message)
    get "/api/v1/calls/#{example_event['payload']['callId']}"
    expect(response).to have_http_status(:ok)
    expect(body.dig("data", "call_id")).to eq(example_event["payload"]["callId"])
  end

  it "returns 404 for an unknown call" do
    get "/api/v1/calls/missing"
    expect(response).to have_http_status(:not_found)
    expect(body.dig("error", "code")).to eq("not_found")
  end

  it "rejects invalid query parameters" do
    [{ page: "0" }, { per_page: "101" }, { caller: "" }, { status: "other" },
     { started_at_from: "2026-11-20" }, { started_at_to: "invalid" },
     { started_at_from: "2026-11-21T00:00:00Z", started_at_to: "2026-11-20T00:00:00Z" },
     { unexpected: "x" }, { page: ["1"] }].each do |query|
      get "/api/v1/calls", params: query
      expect(response).to have_http_status(:bad_request), "#{query.inspect} returned #{response.status}"
      expect(JSON.parse(response.body).dig("error", "code")).to eq("invalid_parameters")
    end
  end

  it "checks the DynamoDB table in the API health endpoint" do
    get "/health"
    expect(response).to have_http_status(:ok)
    expect(body).to eq("status" => "ok", "dynamodb" => "ok")
    allow(CallRepository).to receive(:table_name).and_return("table-that-does-not-exist")
    get "/health"
    expect(response).to have_http_status(:service_unavailable)
    expect(JSON.parse(response.body)).to eq("status" => "unavailable", "dynamodb" => "unavailable")
  end
end
