require "../spec_helper"
require "log/spec"

describe HealthCheck do
  client = AC::SpecHelper.client

  it "reports the build details" do
    response = client.get(HealthCheck.base_route)
    response.status_code.should eq 200
    body = JSON.parse(response.body)
    body["commit"].as_s.should eq App::BUILD_COMMIT
    body["build_time"].as_s.should eq App::BUILD_TIME
  end

  it "reaches the configured redis" do
    Utils::PlaceOSHelpers.redis_ping.should eq "PONG"
    HealthCheck.check_redis.should be_true
  end

  it "stays healthy and logs a warning when redis can't be reached" do
    original = HealthCheck.redis_check
    HealthCheck.redis_check = -> : String { raise IO::Error.new("Connection refused") }

    begin
      Log.capture("staff-api.healthcheck") do |logs|
        response = client.get(HealthCheck.base_route)
        response.status_code.should eq 200
        JSON.parse(response.body)["commit"].as_s.should eq App::BUILD_COMMIT

        logs.check(:warn, /unable to reach redis/)
        logs.entry.exception.try(&.message).should eq "Connection refused"
      end
    ensure
      HealthCheck.redis_check = original
    end
  end
end
