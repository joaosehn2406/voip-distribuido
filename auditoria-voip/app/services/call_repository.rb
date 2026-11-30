require "aws-sdk-dynamodb"
require "set"

# Tabela DynamoDB das chamadas encerradas (padrão "chamadas", chave call_id) + inbox das mensagens
# processadas (padrão "auditoria-mensagens", chave message_id).
#
# Gravação = UMA transação DynamoDB (TransactWriteItems), tudo ou nada (R1):
#   1. registra o messageId no inbox, só se ele é novo;
#   2. grava os dados da chamada, só se o call_id é novo ou já tem exatamente o mesmo conteúdo
#      (impressão digital), e acrescenta o messageId ao conjunto message_ids do item.
# O efeito e a prova de que a mensagem foi processada nunca existem um sem o outro. Se a transação for
# cancelada pela condição 1, a mensagem já foi processada: mesmo envelope = :duplicate (nada é reescrito,
# nem updated_at), envelope diferente = Conflict. O inbox é global: o mesmo messageId em outra chamada
# também é detectado.
#
# Configuração: DYNAMODB_CALLS_TABLE, DYNAMODB_INBOX_TABLE, AWS_REGION e, no MiniStack, DYNAMODB_ENDPOINT.
class CallRepository
  class Conflict < StandardError; end

  LIST_FIELDS = Call::FIELDS.map(&:to_s).freeze
  CLIENT_LOCK = Mutex.new
  MAX_ATTEMPTS = 5

  def self.table_name
    ENV.fetch("DYNAMODB_CALLS_TABLE", "chamadas")
  end

  def self.inbox_table_name
    ENV.fetch("DYNAMODB_INBOX_TABLE", "auditoria-mensagens")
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

  attr_reader :client, :table_name, :inbox_table_name

  def initialize(client: nil, table_name: nil, inbox_table_name: nil)
    @client = client || self.class.client
    @table_name = table_name || self.class.table_name
    @inbox_table_name = inbox_table_name || self.class.inbox_table_name
  end

  def upsert(call, call_fingerprint:, message_id:, envelope_fingerprint:)
    attempt = 0
    begin
      attempt += 1
      now = Call.timestamp(Time.now)
      client.transact_write_items(transact_items: [
        { put: { table_name: inbox_table_name,
                 item: { "message_id" => message_id, "call_id" => call.call_id,
                         "envelope_fingerprint" => envelope_fingerprint, "processed_at" => now },
                 condition_expression: "attribute_not_exists(message_id)" } },
        { update: call_update(call, call_fingerprint, message_id, now) },
      ])
      :processed
    rescue Aws::DynamoDB::Errors::TransactionCanceledException => e
      outcome = cancelled_outcome(e, call, call_fingerprint, message_id, envelope_fingerprint)
      return outcome unless outcome == :retry
      raise if attempt >= MAX_ATTEMPTS

      sleep(rand * 0.05 * attempt) # outra réplica mexendo no mesmo item ao mesmo tempo: tenta de novo
      retry
    end
  end

  # Usado pelos testes e pela inspeção: os messageIds que produziram o efeito desta chamada.
  def message_ids(call_id)
    item = client.get_item(table_name: table_name, key: { "call_id" => call_id }, consistent_read: true,
      projection_expression: "message_ids").item
    item ? item.fetch("message_ids", Set.new).to_a.sort : []
  end

  def find(call_id)
    return nil if call_id.to_s.empty? || call_id.to_s.bytesize > CallCompletedProcessor::MAX_CALL_ID_BYTES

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

  def call_update(call, call_fingerprint, message_id, now)
    names = {}
    values = { ":now" => now, ":cfp" => call_fingerprint, ":mid" => Set[message_id] }
    fields = call.to_item.except("call_id").merge("call_fingerprint" => call_fingerprint, "updated_at" => now)
    sets = fields.each_with_index.map do |(attribute, value), index|
      values[":v#{index}"] = value
      "#{name_ref(names, attribute)} = :v#{index}"
    end
    created = name_ref(names, "created_at")
    sets << "#{created} = if_not_exists(#{created}, :now)"
    condition = "attribute_not_exists(#{name_ref(names, 'call_id')}) OR #{name_ref(names, 'call_fingerprint')} = :cfp"
    { table_name: table_name, key: { "call_id" => call.call_id },
      update_expression: "SET #{sets.join(', ')} ADD #{name_ref(names, 'message_ids')} :mid",
      condition_expression: condition, expression_attribute_names: names, expression_attribute_values: values }
  end

  # Transação cancelada: decide pelo estado gravado (leitura forte), não pela ordem dos motivos.
  def cancelled_outcome(error, call, call_fingerprint, message_id, envelope_fingerprint)
    codes = Array(error.respond_to?(:cancellation_reasons) ? error.cancellation_reasons : nil).map { |r| r.respond_to?(:code) ? r.code : r[:code] }
    return :retry if codes.include?("TransactionConflict")

    processed = client.get_item(table_name: inbox_table_name, key: { "message_id" => message_id },
      consistent_read: true).item
    if processed
      return :duplicate if processed["envelope_fingerprint"] == envelope_fingerprint

      raise Conflict, "messageId already used with different content"
    end
    stored = client.get_item(table_name: table_name, key: { "call_id" => call.call_id }, consistent_read: true,
      projection_expression: "call_fingerprint").item
    raise Conflict, "callId already used with different content" if stored && stored["call_fingerprint"] != call_fingerprint

    :retry
  end

  # Todo atributo vai por placeholder (#a0, #a1...): status, caller etc. são palavras reservadas no DynamoDB.
  def name_ref(names, attribute)
    names.key(attribute) || "#a#{names.size}".tap { |placeholder| names[placeholder] = attribute }
  end

  def projection(names)
    LIST_FIELDS.map { |field| name_ref(names, field) }.join(", ")
  end
end
