ENV["RAILS_ENV"] ||= "test"
require_relative "support/dynamodb"
require_relative "../config/environment"
abort("The Rails environment is running in production mode!") if Rails.env.production?
require "rspec/rails"

DynamoTestTable.install
