require "aws-sdk-sqs"
require "json"

class SqsConsumer
  # demo_delay: segundos entre aplicar o efeito e confirmar a mensagem (DEMO_DELAY_SECONDS, só para a
  # demonstração do F2: dá tempo de matar o consumidor com o efeito gravado e a mensagem ainda não apagada).
  def initialize(client:, queue_url:, logger:, health: nil, visibility_timeout: 120, random: Random.new,
    processor: CallCompletedProcessor, demo_delay: 0)
    @client, @queue_url, @logger = client, queue_url, logger
    @processor = processor
    @demo_delay = demo_delay
    @health = health
    @visibility_timeout, @random = visibility_timeout, random
    @stopping = false
  end

  def stop
    @stopping = true
  end

  def run
    @logger.info("SQS consumer started")
    failures = 0
    until @stopping
      begin
        @health&.cycle
        messages = @client.receive_message(queue_url: @queue_url, max_number_of_messages: 10,
          wait_time_seconds: 20, visibility_timeout: @visibility_timeout).messages
        @health&.queue_success
        failures = 0
        messages.each { |message| process(message) } unless @stopping
      rescue StandardError => e
        @health&.queue_failure
        @logger.error("SQS receive failed: #{e.class}")
        failures += 1
        delay = @random.rand * [2**[failures - 1, 5].min, 30].min
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + delay
        until @stopping || (remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)) <= 0
          sleep [remaining, 0.25].min
        end
      end
    end
    @logger.info("SQS consumer stopped")
  end

  def process(message)
    body = self.class.unwrap(message.body)
    result = @processor.call(body)
    if @demo_delay.positive?
      @logger.warn("DEMO: efeito aplicado (call_id=#{call_id_of(body)} result=#{result}); " \
        "confirmando a mensagem em #{@demo_delay}s (DEMO_DELAY_SECONDS)")
      sleep @demo_delay
    end
    @client.delete_message(queue_url: @queue_url, receipt_handle: message.receipt_handle)
    @logger.info("SQS message processed: sqs_id=#{message.message_id} message_id=#{message_id_of(body)} " \
      "call_id=#{call_id_of(body)} result=#{result}")
  rescue StandardError => e
    @logger.error("SQS message failed: sqs_id=#{message.message_id} message_id=#{message_id_of(body)} " \
      "call_id=#{call_id_of(body)} error=#{e.class} detail=#{e.message.to_s[0, 200].inspect}")
  end

  # Com o fanout pelo SNS a assinatura usa raw delivery (o corpo é o envelope). Se vier embrulhado mesmo assim
  # (assinatura sem raw delivery), usa o "Message" da notificação.
  def self.unwrap(body)
    data = JSON.parse(body)
    data.is_a?(Hash) && data["Type"] == "Notification" && data["Message"].is_a?(String) ? data["Message"] : body
  rescue StandardError
    body
  end

  private

  def call_id_of(body)
    JSON.parse(body.to_s).dig("payload", "callId") || "-"
  rescue StandardError
    "-"
  end

  def message_id_of(body)
    JSON.parse(body.to_s)["messageId"] || "-"
  rescue StandardError
    "-"
  end
end
