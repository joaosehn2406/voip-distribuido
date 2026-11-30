require "rails_helper"

RSpec.describe "Application" do
  it "boots in API-only mode without Active Record and reaches the DynamoDB table" do
    expect(Rails.application.config.api_only).to be(true)
    expect(defined?(ActiveRecord::Railtie)).to be_nil
    expect(CallRepository.new.healthy?).to be(true)
  end
end
