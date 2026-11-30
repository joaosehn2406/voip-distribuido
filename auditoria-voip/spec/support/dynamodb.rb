require "securerandom"
require "uri"

# Os testes usam um DynamoDB de verdade (MiniStack local): cada execução cria uma tabela temporária,
# limpa os itens antes de cada exemplo e apaga a tabela no fim.
module DynamoTestTable
  LOCAL_HOSTS = %w[localhost 127.0.0.1 ::1 ministack].freeze

  endpoint = URI.parse(ENV.fetch("DYNAMODB_ENDPOINT", ""))
  unless endpoint.scheme == "http" && LOCAL_HOSTS.include?(endpoint.host)
    abort "Defina DYNAMODB_ENDPOINT com um MiniStack local (ex.: http://localhost:4566) para rodar os testes"
  end
  ENV["AWS_ACCESS_KEY_ID"] ||= "test"
  ENV["AWS_SECRET_ACCESS_KEY"] ||= "test"
  ENV["AWS_REGION"] ||= "us-east-1"
  ENV["DYNAMODB_CALLS_TABLE"] = "chamadas-test-#{SecureRandom.hex(6)}"
  ENV["DYNAMODB_INBOX_TABLE"] = "mensagens-test-#{SecureRandom.hex(6)}"

  def self.client
    CallRepository.client
  end

  def self.name
    ENV.fetch("DYNAMODB_CALLS_TABLE")
  end

  def self.inbox
    ENV.fetch("DYNAMODB_INBOX_TABLE")
  end

  def self.items(table = name)
    result = []
    params = { table_name: table }
    loop do
      page = client.scan(params)
      result.concat(page.items)
      break unless page.last_evaluated_key

      params[:exclusive_start_key] = page.last_evaluated_key
    end
    result
  end

  def self.count
    items.size
  end

  # messageIds que produziram o efeito no item da chamada (conjunto message_ids)
  def self.messages(call_id)
    CallRepository.new.message_ids(call_id)
  end

  # Itens do inbox (uma linha por messageId processado)
  def self.inbox_items
    items(inbox)
  end

  def self.clear
    items.each { |item| client.delete_item(table_name: name, key: { "call_id" => item["call_id"] }) }
    inbox_items.each { |item| client.delete_item(table_name: inbox, key: { "message_id" => item["message_id"] }) }
  end

  def self.install
    RSpec.configure do |config|
      config.before(:suite) do
        DynamoTestTable.client.create_table(table_name: DynamoTestTable.name, billing_mode: "PAY_PER_REQUEST",
          attribute_definitions: [{ attribute_name: "call_id", attribute_type: "S" }],
          key_schema: [{ attribute_name: "call_id", key_type: "HASH" }])
        DynamoTestTable.client.wait_until(:table_exists, table_name: DynamoTestTable.name) { |w| w.delay = 0.2 }
        DynamoTestTable.client.create_table(table_name: DynamoTestTable.inbox, billing_mode: "PAY_PER_REQUEST",
          attribute_definitions: [{ attribute_name: "message_id", attribute_type: "S" }],
          key_schema: [{ attribute_name: "message_id", key_type: "HASH" }])
        DynamoTestTable.client.wait_until(:table_exists, table_name: DynamoTestTable.inbox) { |w| w.delay = 0.2 }
      end
      config.before { DynamoTestTable.clear }
      config.after(:suite) do
        DynamoTestTable.client.delete_table(table_name: DynamoTestTable.name)
        DynamoTestTable.client.delete_table(table_name: DynamoTestTable.inbox)
      end
    end
  end
end
