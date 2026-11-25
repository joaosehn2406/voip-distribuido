require "aws-sdk-dynamodb"

# Tabela DynamoDB das chamadas encerradas (padrão "chamadas"), chave de partição call_id.
#
# Gravação = upsert idempotente em dois passos atômicos e condicionais:
#   1. grava os dados da chamada, só se o call_id é novo ou já tem exatamente o mesmo conteúdo
#      (impressão digital); senão, Conflict;
#   2. registra o messageId no mapa "messages" do item, só se ele é novo ou já tem o mesmo envelope;
#      senão, Conflict. O valor antigo diz se a mensagem já tinha sido processada (:duplicate).
# Se o processo cair entre os passos, a reentrega refaz o passo 1 (sem efeito) e completa o 2.
#
# Configuração: DYNAMODB_CALLS_TABLE, AWS_REGION e, no MiniStack, DYNAMODB_ENDPOINT.
class CallRepository
  class Conflict < StandardError; end

  LIST_FIELDS = Call::FIELDS.map(&:to_s).freeze
  CLIENT_LOCK = Mutex.new

  def self.table_name
    ENV.fetch("DYNAMODB_CALLS_TABLE", "chamadas")
  end

  def self.client_options
    options = { region: ENV.fetch("AWS_REGION", "us-east-1"), http_open_timeout: 2, http_read_timeout: 10, retry_limit: 2 }
    endpoint = ENV["DYNAMODB_ENDPOINT"]
    options[:endpoint] = endpoint if endpoint && !endpoint.empty?
    options
  end

  def self.build_client(**overrides)
    Aws::DynamoDB::Client.new(**client_options, **overrides)
  end

  # Um cliente por configuração: na AWS as credenciais da task role são buscadas uma vez só.
  def self.client
    options = client_options
    CLIENT_LOCK.synchronize do
      @clients ||= {}
      @clients[options] ||= build_client
    end
  end

  attr_reader :client, :table_name

  def initialize(client: nil, table_name: nil)
    @client = client || self.class.client
    @table_name = table_name || self.class.table_name
  end

  def upsert(call, call_fingerprint:, message_id:, envelope_fingerprint:)
    write_call(call, call_fingerprint)
    old = client.update_item(table_name: table_name, key: { "call_id" => call.call_id },
      update_expression: "SET #messages.#mid = :efp",
      condition_expression: "attribute_not_exists(#messages.#mid) OR #messages.#mid = :efp",
      expression_attribute_names: { "#messages" => "messages", "#mid" => message_id },
      expression_attribute_values: { ":efp" => envelope_fingerprint },
      return_values: "ALL_OLD").attributes
    old&.dig("messages", message_id) ? :duplicate : :processed
  rescue Aws::DynamoDB::Errors::ConditionalCheckFailedException
    raise Conflict, "messageId already used with different content"
  end

  def find(call_id)
    return nil if call_id.to_s.empty? || call_id.to_s.bytesize > 1024

    names = {}
    item = client.get_item(table_name: table_name, key: { "call_id" => call_id },
      projection_expression: projection(names), expression_attribute_names: names).item
    item && Call.from_item(item)
  end

  # Scan com filtro no DynamoDB; quem chama ordena e pagina. started_from/started_to são Time.
  def list(caller: nil, callee: nil, status: nil, started_from: nil, started_to: nil)
    names = {}
    values = {}
    conditions = []
    { "caller" => caller, "callee" => callee, "status" => status }.each do |attribute, value|
      next if value.nil?

      conditions << "#{name_ref(names, attribute)} = :#{attribute}"
      values[":#{attribute}"] = value
    end
    { ">=" => started_from, "<=" => started_to }.each_with_index do |(operator, time), index|
      next if time.nil?

      conditions << "#{name_ref(names, 'started_at')} #{operator} :t#{index}"
      values[":t#{index}"] = Call.timestamp(time)
    end

    params = { table_name: table_name, projection_expression: projection(names), expression_attribute_names: names }
    params.merge!(filter_expression: conditions.join(" AND "), expression_attribute_values: values) if conditions.any?
    calls = []
    loop do
      page = client.scan(params)
      calls.concat(page.items.map { |item| Call.from_item(item) })
      break unless page.last_evaluated_key

      params[:exclusive_start_key] = page.last_evaluated_key
    end
    calls
  end

  def healthy?
    client.describe_table(table_name: table_name)
    true
  rescue StandardError
    false
  end

  private

  def write_call(call, call_fingerprint)
    now = Call.timestamp(Time.now)
    names = {}
    values = { ":now" => now, ":empty" => {}, ":cfp" => call_fingerprint }
    fields = call.to_item.except("call_id").merge("call_fingerprint" => call_fingerprint, "updated_at" => now)
    sets = fields.each_with_index.map do |(attribute, value), index|
      values[":v#{index}"] = value
      "#{name_ref(names, attribute)} = :v#{index}"
    end
    created = name_ref(names, "created_at")
    messages = name_ref(names, "messages")
    sets << "#{created} = if_not_exists(#{created}, :now)" << "#{messages} = if_not_exists(#{messages}, :empty)"
    condition = "attribute_not_exists(#{name_ref(names, 'call_id')}) OR #{name_ref(names, 'call_fingerprint')} = :cfp"

    client.update_item(table_name: table_name, key: { "call_id" => call.call_id },
      update_expression: "SET #{sets.join(', ')}", condition_expression: condition,
      expression_attribute_names: names, expression_attribute_values: values)
  rescue Aws::DynamoDB::Errors::ConditionalCheckFailedException
    raise Conflict, "callId already used with different content"
  end

  # Todo atributo vai por placeholder (#a0, #a1...): status, caller etc. são palavras reservadas no DynamoDB.
  def name_ref(names, attribute)
    names.key(attribute) || "#a#{names.size}".tap { |placeholder| names[placeholder] = attribute }
  end

  def projection(names)
    LIST_FIELDS.map { |field| name_ref(names, field) }.join(", ")
  end
end
