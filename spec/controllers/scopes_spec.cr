require "../spec_helper"
require "./helpers/api_spec_helper"

# Scope checks refuse a request with a 403 before the route runs, so allowed requests are compared
# with what the `public` scope gets rather than setting up data for every controller.
module ScopesSpec
  alias Scope = PlaceOS::Model::UserJWT::Scope

  # a route per controller, keyed by the controller's scope
  READS = {
    "asset_categories"      => "/api/staff/v1/asset_categories",
    "asset_purchase_orders" => "/api/staff/v1/asset_purchase_orders",
    "asset_types"           => "/api/staff/v1/asset_types",
    "assets"                => "/api/staff/v1/assets",
    "bookings"              => "/api/staff/v1/bookings",
    "calendars"             => "/api/staff/v1/calendars",
    "desks"                 => "/api/staff/v1/desks/features",
    "events"                => "/api/staff/v1/events",
    "groups"                => "/api/staff/v1/groups",
    "guests"                => "/api/staff/v1/guests",
    "place"                 => "/api/staff/v1/place",
    "spaces"                => "/api/staff/v1/spaces",
    "staff"                 => "/api/staff/v1/people",
    "surveys"               => "/api/staff/v1/surveys",
    "teams"                 => "/api/staff/v1/teams/team/channel",
    "tenants"               => "/api/staff/v1/tenants",
    "users"                 => "/api/staff/v1/users/current",
  }

  # method and path
  WRITES = {
    {"asset_categories", "POST", "/api/staff/v1/asset_categories"},
    {"asset_purchase_orders", "POST", "/api/staff/v1/asset_purchase_orders"},
    {"asset_types", "POST", "/api/staff/v1/asset_types"},
    {"assets", "POST", "/api/staff/v1/assets"},
    {"assets", "POST", "/api/staff/v1/assets/bulk"},
    {"bookings", "POST", "/api/staff/v1/bookings"},
    {"bookings", "POST", "/api/staff/v1/bookings/1/attendee"},
    {"events", "POST", "/api/staff/v1/events"},
    {"events", "POST", "/api/staff/v1/events/1/attendee"},
    {"events", "PATCH", "/api/staff/v1/events/1/metadata/sys-none"},
    {"events", "POST", "/api/staff/v1/events/1/guests/a@b.com/check_in"},
    {"guests", "POST", "/api/staff/v1/guests"},
    {"guests", "PATCH", "/api/staff/v1/guests/none@scopes.com"},
    {"guests", "PATCH", "/api/staff/v1/guests/none@scopes.com/catering"},
    {"guests", "DELETE", "/api/staff/v1/guests/none@scopes.com/catering"},
    {"surveys", "POST", "/api/staff/v1/surveys"},
    {"teams", "POST", "/api/staff/v1/teams/team/channel"},
    {"tenants", "POST", "/api/staff/v1/tenants"},
  }

  # POSTs that only read
  CLASHES = {
    "bookings" => "/api/staff/v1/bookings/clashing-assets",
    "events"   => "/api/staff/v1/events/clashing-assets",
  }

  # `ScopesSpec.headers("events.read", "users")`
  def self.headers(*scopes : String) : HTTP::Headers
    parsed = scopes.to_a.map { |scope| Scope.from_json(JSON::PullParser.new(scope.to_json)) }
    ApiSpec::Authentication.headers(scope: parsed)
  end

  # an invalid body, so nothing is saved when the request is allowed
  def self.status(method : String, path : String, headers : HTTP::Headers) : Int32
    AC::SpecHelper.client.exec(method, path, headers: headers, body: method == "GET" ? nil : "[").status_code
  rescue JSON::ParseException
    # the body is parsed after the filters, so the scope check let the request through
    400
  end

  def self.should_allow(method : String, path : String, *scopes : String)
    expected = status(method, path, headers("public"))
    expected.should_not eq 401
    expected.should_not eq 403
    status(method, path, headers(*scopes)).should eq expected
  end

  def self.should_refuse(method : String, path : String, *scopes : String)
    status(method, path, headers(*scopes)).should eq 403
  end
end

describe Utils::ResourceScopes do
  client = AC::SpecHelper.client

  describe "reads" do
    ScopesSpec::READS.each do |scope, path|
      it "need read access to #{scope} or public" do
        ScopesSpec.should_allow("GET", path, scope)
        ScopesSpec.should_allow("GET", path, "#{scope}.read")
        ScopesSpec.should_allow("GET", path, "public.read")

        ScopesSpec.should_refuse("GET", path, "#{scope}.write")
        ScopesSpec.should_refuse("GET", path, "public.write")
        ScopesSpec.should_refuse("GET", path, "unrelated")
      end
    end
  end

  describe "writes" do
    ScopesSpec::WRITES.each do |(scope, method, path)|
      it "need write access to #{scope} or public: #{method} #{path}" do
        ScopesSpec.should_allow(method, path, scope)
        ScopesSpec.should_allow(method, path, "#{scope}.write")
        ScopesSpec.should_allow(method, path, "public.write")

        ScopesSpec.should_refuse(method, path, "#{scope}.read")
        ScopesSpec.should_refuse(method, path, "public.read")
        ScopesSpec.should_refuse(method, path, "unrelated")
      end
    end
  end

  ScopesSpec::CLASHES.each do |scope, path|
    it "treats #{scope} clashing-assets as a read" do
      ScopesSpec.should_allow("POST", path, "#{scope}.read")
      ScopesSpec.should_allow("POST", path, "public.read")
      ScopesSpec.should_refuse("POST", path, "#{scope}.write")
      ScopesSpec.should_refuse("POST", path, "unrelated")
    end
  end

  it "doesn't let one controller's scope access another" do
    ScopesSpec.should_refuse("GET", ScopesSpec::READS["bookings"], "events")
    ScopesSpec.should_refuse("GET", ScopesSpec::READS["events"], "bookings")
    # `guest` is a visitor's token, `guests` the controller
    ScopesSpec.should_refuse("GET", ScopesSpec::READS["guests"], "guest")
  end

  it "combines separate read and write scopes" do
    path = "/api/staff/v1/events"
    ScopesSpec.should_allow("GET", path, "events.read", "events.write")
    ScopesSpec.should_allow("POST", path, "events.read", "events.write")
    ScopesSpec.should_allow("GET", path, "events.write", "events.read")
    ScopesSpec.should_allow("POST", path, "events.write", "events.read")
  end

  it "requires a scope to read routes visitors can use" do
    {
      "events" => {"/api/staff/v1/events/1", "/api/staff/v1/events/1/metadata/sys-none"},
      "guests" => {"/api/staff/v1/guests/none@scopes.com", "/api/staff/v1/guests/none@scopes.com/bookings",
                   "/api/staff/v1/guests/none@scopes.com/catering", "/api/staff/v1/guests/none@scopes.com/catering/menu"},
    }.each do |scope, paths|
      paths.each do |path|
        ScopesSpec.should_allow("GET", path, "#{scope}.read")
        ScopesSpec.should_refuse("GET", path, "#{scope}.write")
        ScopesSpec.should_refuse("GET", path, "unrelated")
      end
    end
  end

  it "keeps visitor tokens working on their own guest record only" do
    # the id `Mock::Token.office_guest` is issued for
    email = "amit@redant.com.au"
    tenant_id = get_tenant.id
    Guest.where(tenant_id: tenant_id, email: email).delete_all
    guest = Guest.create!(tenant_id: tenant_id, email: email, name: "Amit")
    headers = Mock::Headers.office365_guest("event", "sys-none")
    headers["Content-Type"] = "application/json"
    path = "/api/staff/v1/guests/#{email}"

    client.get(path, headers: headers).status_code.should eq 200
    client.patch(path, headers: headers, body: {name: "Amit G"}.to_json).status_code.should eq 200
    client.get("/api/staff/v1/guests", headers: headers).status_code.should eq 403
    client.delete(path, headers: headers).status_code.should eq 403
    Guest.find?(guest.id).should_not be_nil
  ensure
    guest.try &.destroy
  end

  it "still allows unauthenticated requests for public bookings" do
    now = Time.utc.to_unix
    response = client.get("/api/staff/v1/bookings?type=desk&period_start=#{now}&period_end=#{now + 3600}", headers: Mock::Headers.office365_no_auth)
    response.status_code.should eq 200
  end

  it "only allows the public scope to debug tokens" do
    path = "/api/staff/v1/admin/debug_token"
    client.get(path, headers: ScopesSpec.headers("public")).status_code.should eq 200
    ScopesSpec.should_refuse("GET", path, "admin")
    ScopesSpec.should_refuse("GET", path, "admin.read")
  end

  it "applies to MCP tool calls" do
    router = ActionController::SpecHelper.new
    App::MCP.mount(router)

    headers = ScopesSpec.headers("users.read", "surveys.read")
    headers["Accept"] = "application/json"
    call = ->(tool : String) {
      body = {
        jsonrpc: "2.0", id: 1, method: "tools/call",
        params: {name: "call_read_only", arguments: {name: tool, arguments: {} of String => String}},
      }.to_json
      response = router.hot_topic.post(App::MCP::PATH, headers: headers, body: body)
      response.status_code.should eq 200
      JSON.parse(response.body)["result"]
    }

    call.call("surveys_index")["structuredContent"]["status"].should eq 200
    refused = call.call("tenants_index")
    refused["isError"].should eq true
    refused.to_json.should contain "403"
  end
end
