# Health check, reports the build commit and build time of the running service
@[AC::MCP(hide: true)]
class HealthCheck < ActionController::Base
  base "/api/staff/v1"

  Log = ::App::Log.for("healthcheck")

  record BuildInfo, commit : String, build_time : String do
    include JSON::Serializable
  end

  # Get the service build details.
  @[AC::Route::GET("/")]
  def index : BuildInfo
    self.class.check_redis
    BuildInfo.new(commit: App::BUILD_COMMIT, build_time: App::BUILD_TIME)
  end

  # pings redis, replaceable in specs to simulate an outage
  class_property redis_check : Proc(String) = -> { Utils::PlaceOSHelpers.redis_ping }

  # Logs a warning when redis can't be reached. The service stays up without it,
  # but signals to drivers and the cached room schedules stop working.
  def self.check_redis : Bool
    redis_check.call
    true
  rescue error
    Log.warn(exception: error) { "unable to reach redis at #{redacted_redis_url}, signals and cached room schedules are unavailable" }
    false
  end

  # the redis url without credentials
  private def self.redacted_redis_url : String
    uri = URI.parse(App::REDIS_URL)
    uri.user = nil
    uri.password = nil
    uri.to_s
  rescue
    "an invalid REDIS_URL"
  end
end
