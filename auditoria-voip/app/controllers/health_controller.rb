class HealthController < ApplicationController
  # 200 só quando a tabela DynamoDB das chamadas responde (DescribeTable).
  def show
    if CallRepository.new.healthy?
      render json: { status: "ok", dynamodb: "ok" }
    else
      render json: { status: "unavailable", dynamodb: "unavailable" }, status: :service_unavailable
    end
  end
end
