class HealthController < ApplicationController
  def show
    if CallRepository.new.healthy?
      render json: { status: "ok", dynamodb: "ok" }
    else
      render json: { status: "unavailable", dynamodb: "unavailable" }, status: :service_unavailable
    end
  end
end
