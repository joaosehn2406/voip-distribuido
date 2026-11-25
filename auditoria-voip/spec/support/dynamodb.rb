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

  def self.client
    CallRepository.client
  end

  def self.name
    ENV.fetch("DYNAMODB_CALLS_TABLE")
  end

  def self.items
    result = []
    params = { table_name: name }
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

  def self.messages(call_id)
    client.get_item(table_name: name, key: { "call_id" => call_id }).item&.fetch("messages", {}) || {}
  end

  def self.clear
    items.each { |item| client.delete_item(table_name: name, key: { "call_id" => item["call_id"] }) }
  end

  def self.install
    RSpec.configure do |config|
      config.before(:suite) do
        DynamoTestTable.client.create_table(table_name: DynamoTestTable.name, billing_mode: "PAY_PER_REQUEST",
          attribute_definitions: [{ attribute_name: "call_id", attribute_type: "S" }],
          key_schema: [{ attribute_name: "call_id", key_type: "HASH" }])
        DynamoTestTable.client.wait_until(:table_exists, table_name: DynamoTestTable.name) { |w| w.delay = 0.2 }
      end
      config.before { DynamoTestTable.clear }
      config.after(:suite) { DynamoTestTable.client.delete_table(table_name: DynamoTestTable.name) }
    end
  end
end
