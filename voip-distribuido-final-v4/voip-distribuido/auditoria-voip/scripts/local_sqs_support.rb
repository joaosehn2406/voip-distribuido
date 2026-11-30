require "aws-sdk-sqs"
require "aws-sdk-dynamodb"
require "json"
require "uri"

module LocalAws
  # Os scripts locais só falam com um MiniStack explícito, nunca com a AWS real.
  def self.endpoint!(variable)
    endpoint = URI.parse(ENV.fetch(variable))
    unless endpoint.scheme == "http" && %w[localhost 127.0.0.1 ::1 ministack].include?(endpoint.host) &&
        endpoint.userinfo.nil? && endpoint.path.to_s.empty? && endpoint.query.nil? && endpoint.fragment.nil?
      abort "#{variable} must be an explicit local HTTP endpoint without a path"
    end
    endpoint
  end

  def self.options(endpoint)
    { endpoint: endpoint.to_s, region: ENV.fetch("AWS_REGION", "us-east-1"), credentials: Aws::Credentials.new("test", "test") }
  end
end

module LocalSqs
  def self.client_and_endpoint
    endpoint = LocalAws.endpoint!("SQS_ENDPOINT")
    [Aws::SQS::Client.new(**LocalAws.options(endpoint)), endpoint]
  end
end

module LocalDynamoDB
  def self.client
    Aws::DynamoDB::Client.new(**LocalAws.options(LocalAws.endpoint!("DYNAMODB_ENDPOINT")))
  end
end
