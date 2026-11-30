require "time"

# Chamada encerrada, como fica guardada na tabela DynamoDB "chamadas" (um item por call_id).
# Os horários vão como texto ISO 8601 em UTC com 6 casas decimais: a ordem do texto é a ordem do tempo,
# o que permite filtrar por intervalo direto no DynamoDB.
class Call
  STATUSES = %w[answered missed rejected].freeze
  FIELDS = %i[call_id caller callee started_at answered_at ended_at duration_seconds status created_at updated_at].freeze
  TIME_FIELDS = %i[started_at answered_at ended_at created_at updated_at].freeze

  attr_reader(*FIELDS)

  def initialize(**attributes)
    unknown = attributes.keys - FIELDS
    raise ArgumentError, "unknown attributes: #{unknown.join(', ')}" if unknown.any?

    FIELDS.each { |field| instance_variable_set(:"@#{field}", attributes[field]) }
  end

  def self.timestamp(time)
    time&.utc&.iso8601(6)
  end

  def self.from_item(item)
    attributes = FIELDS.to_h do |field|
      value = item[field.to_s]
      value = Time.iso8601(value).utc if value && TIME_FIELDS.include?(field)
      value = Integer(value) if value && field == :duration_seconds # o SDK devolve números como BigDecimal
      [field, value]
    end
    new(**attributes)
  end

  # Só os dados da chamada; created_at e updated_at ficam com o repositório.
  def to_item
    { "call_id" => call_id, "caller" => caller, "callee" => callee,
      "started_at" => self.class.timestamp(started_at), "answered_at" => self.class.timestamp(answered_at),
      "ended_at" => self.class.timestamp(ended_at), "duration_seconds" => duration_seconds, "status" => status }.compact
  end
end
