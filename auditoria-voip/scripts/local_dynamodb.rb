require_relative "local_sqs_support"

# Tabela das chamadas no MiniStack (no ECS quem cria é o Terraform).
client = LocalDynamoDB.client
name = ENV.fetch("DYNAMODB_CALLS_TABLE", "chamadas")
abort "Invalid table name" unless /\A[a-zA-Z0-9_.-]{3,255}\z/.match?(name)

case ARGV.fetch(0, "")
when "setup"
  begin
    client.create_table(table_name: name, billing_mode: "PAY_PER_REQUEST",
      attribute_definitions: [{ attribute_name: "call_id", attribute_type: "S" }],
      key_schema: [{ attribute_name: "call_id", key_type: "HASH" }])
  rescue Aws::DynamoDB::Errors::ResourceInUseException
  end
  client.wait_until(:table_exists, table_name: name) { |w| w.delay = 0.5 }
  puts "Local table ready: #{name}"
when "show"
  call_id = ARGV.fetch(1)
  item = client.get_item(table_name: name, key: { "call_id" => call_id }).item
  abort "Call #{call_id} not found" unless item
  plain = item.except("messages").transform_values { |v| v.is_a?(BigDecimal) && v.frac.zero? ? v.to_i : v }
  puts JSON.pretty_generate(plain.merge("messages" => item.fetch("messages", {}).keys))
else
  abort "Usage: ruby scripts/local_dynamodb.rb setup|show CALL_ID"
end
