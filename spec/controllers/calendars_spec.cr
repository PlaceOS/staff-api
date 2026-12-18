require "../spec_helper"

describe Calendars do
  client = AC::SpecHelper.client
  headers = Mock::Headers.office365_guest

  it "#index should return a list of calendars" do
    WebMock.stub(:post, "https://login.microsoftonline.com/bb89674a-238b-4b7d-91ec-6bebad83553a/oauth2/v2.0/token")
      .to_return(body: File.read("./spec/fixtures/tokens/o365_token.json"))
    WebMock.stub(:get, "https://graph.microsoft.com/v1.0/users/dev%40acaprojects.onmicrosoft.com/calendars")
      .to_return(body: File.read("./spec/fixtures/calendars/o365/show.json"))

    # instantiate the controller
    client.get(CALENDARS_BASE, headers: headers).status_code.should eq(200)
  end

  it "#index retries Azure B2B guests using their tenant-local directory account" do
    guest_email = "will@place.technology"
    guest_upn = "will_place.technology#EXT#@0cbfs.onmicrosoft.com"
    guest_id = "8f5c0f2e-4a7d-4f6e-9b1c-3d2e1f0a9b8c"
    guest_headers = Mock::Headers.office365_normal_user(guest_email)
    calendar_requests = [] of String

    WebMock.stub(:post, "https://login.microsoftonline.com/bb89674a-238b-4b7d-91ec-6bebad83553a/oauth2/v2.0/token")
      .to_return(body: File.read("./spec/fixtures/tokens/o365_token.json"))
    WebMock.stub(:get, /^https:\/\/graph\.microsoft\.com\/v1\.0\/users\?.*/)
      .to_return(body: %({"value":[{"id":"#{guest_id}","userPrincipalName":"#{guest_upn}","mail":"#{guest_email}","displayName":"Will","businessPhones":[],"contacts":[]}]}))
    WebMock.stub(:get, /^https:\/\/graph\.microsoft\.com\/v1\.0\/users\/[^\/]+\/calendars/)
      .to_return do |request|
        resource = request.resource.to_s
        calendar_requests << resource
        if calendar_requests.size == 1 || resource.includes?(URI.encode_path(guest_upn.downcase))
          HTTP::Client::Response.new(400, body: %({"error":{"code":"ErrorInvalidUser","message":"The requested user '#{guest_email}' is invalid."}}))
        else
          HTTP::Client::Response.new(200, body: %({"value":[{"id":"guest-calendar","name":"Calendar","canEdit":true,"isDefaultCalendar":true,"owner":{"name":"Will","address":"#{guest_upn}"}}]}))
        end
      end

    response = client.get(CALENDARS_BASE, headers: guest_headers)
    response.status_code.should eq(200)
    JSON.parse(response.body).as_a.map(&.["id"].as_s).should eq [guest_email]
    calendar_requests.size.should eq(2)
    calendar_requests.last.includes?(guest_id).should be_true
  end

  it "#index does not retry as a directory account that isn't the caller's" do
    guest_email = "will@place.technology"
    other_id = "1b2c3d4e-0000-4f6e-9b1c-3d2e1f0a9b8c"
    guest_headers = Mock::Headers.office365_normal_user(guest_email)
    calendar_requests = [] of String

    WebMock.stub(:post, "https://login.microsoftonline.com/bb89674a-238b-4b7d-91ec-6bebad83553a/oauth2/v2.0/token")
      .to_return(body: File.read("./spec/fixtures/tokens/o365_token.json"))
    # the lookup answers with somebody else, as a filter that was tampered with would
    WebMock.stub(:get, /^https:\/\/graph\.microsoft\.com\/v1\.0\/users\?.*/)
      .to_return(body: %({"value":[{"id":"#{other_id}","userPrincipalName":"ceo@corp.com","mail":"ceo@corp.com","displayName":"CEO","businessPhones":[],"contacts":[]}]}))
    WebMock.stub(:get, /^https:\/\/graph\.microsoft\.com\/v1\.0\/users\/[^\/]+\/calendars/)
      .to_return do |request|
        resource = request.resource.to_s
        calendar_requests << resource
        if resource.includes?(other_id) || resource.includes?("ceo")
          HTTP::Client::Response.new(200, body: %({"value":[{"id":"ceo-calendar","name":"Calendar","canEdit":true,"isDefaultCalendar":true,"owner":{"name":"CEO","address":"ceo@corp.com"}}]}))
        else
          HTTP::Client::Response.new(400, body: %({"error":{"code":"ErrorInvalidUser","message":"The requested user '#{guest_email}' is invalid."}}))
        end
      end

    response = client.get(CALENDARS_BASE, headers: guest_headers)
    response.status_code.should eq(500)
    calendar_requests.size.should eq(1)
    calendar_requests.none? { |resource| resource.includes?(other_id) || resource.includes?("ceo") }.should be_true
  end

  it "#index does not retry users whose directory account is their email" do
    email = "member@place.technology"
    member_headers = Mock::Headers.office365_normal_user(email)
    calendar_requests = [] of String
    directory_requests = 0

    WebMock.stub(:post, "https://login.microsoftonline.com/bb89674a-238b-4b7d-91ec-6bebad83553a/oauth2/v2.0/token")
      .to_return(body: File.read("./spec/fixtures/tokens/o365_token.json"))
    WebMock.stub(:get, /^https:\/\/graph\.microsoft\.com\/v1\.0\/users\?.*/)
      .to_return do |_request|
        directory_requests += 1
        HTTP::Client::Response.new(200, body: %({"value":[{"id":"member-id","userPrincipalName":"#{email}","mail":"#{email}","displayName":"Member","businessPhones":[],"contacts":[]}]}))
      end
    WebMock.stub(:get, /^https:\/\/graph\.microsoft\.com\/v1\.0\/users\/[^\/]+\/calendars/)
      .to_return do |request|
        calendar_requests << request.resource.to_s
        HTTP::Client::Response.new(400, body: %({"error":{"code":"ErrorInvalidUser","message":"The requested user '#{email}' is invalid."}}))
      end

    response = client.get(CALENDARS_BASE, headers: member_headers)
    response.status_code.should eq(500)
    directory_requests.should eq(1)
    calendar_requests.size.should eq(1)
  end

  it "#index uses /me for a delegated current user instead of looking them up" do
    email = "willeeee@gmail.com"
    guest_headers = Mock::Headers.office365_normal_user(email)
    user = Mock::Token.generate_normal_auth_user(email)
    previous = PlaceOSDirectSpec.set_tokens(user, "delegated-#{Random::Secure.hex(8)}")
    directory_requests = 0
    calendar_requests = [] of String

    WebMock.stub(:get, /^https:\/\/graph\.microsoft\.com\/v1\.0\/users\?.*/)
      .to_return do |_request|
        directory_requests += 1
        HTTP::Client::Response.new(200, body: %({"value":[]}))
      end
    WebMock.stub(:get, "https://graph.microsoft.com/v1.0/me/calendars")
      .to_return do |request|
        calendar_requests << request.resource.to_s
        HTTP::Client::Response.new(200, body: %({"value":[{"id":"guest-calendar","name":"Calendar","canEdit":true,"isDefaultCalendar":true,"owner":{"name":"Guest","address":"#{email}"}}]}))
      end

    begin
      PlaceOSDirectSpec.with_delegated_tenant do
        response = client.get(CALENDARS_BASE, headers: guest_headers)
        response.status_code.should eq(200)
        JSON.parse(response.body).as_a.map(&.["id"].as_s).should eq [email]
      end
    ensure
      PlaceOSDirectSpec.restore_tokens(user.id.not_nil!, previous)
    end

    directory_requests.should eq(0)
    calendar_requests.size.should eq(1)
    calendar_requests.first.should eq("/v1.0/me/calendars")
  end

  it "#index returns no calendars when a delegated B2B guest has no Exchange mailbox" do
    email = "willeeee@gmail.com"
    guest_headers = Mock::Headers.office365_normal_user(email)
    user = Mock::Token.generate_normal_auth_user(email)
    previous = PlaceOSDirectSpec.set_tokens(user, "delegated-#{Random::Secure.hex(8)}")
    directory_requests = 0

    WebMock.stub(:get, /^https:\/\/graph\.microsoft\.com\/v1\.0\/users\?.*/)
      .to_return do |_request|
        directory_requests += 1
        HTTP::Client::Response.new(200, body: %({"value":[]}))
      end
    WebMock.stub(:get, "https://graph.microsoft.com/v1.0/me/calendars")
      .to_return(status: 404, body: %({"error":{"code":"MailboxNotEnabledForRESTAPI","message":"The mailbox is either inactive, soft-deleted, or is hosted on-premise."}}))

    begin
      PlaceOSDirectSpec.with_delegated_tenant do
        response = client.get(CALENDARS_BASE, headers: guest_headers)
        response.status_code.should eq(200)
        JSON.parse(response.body).as_a.should be_empty
      end
    ensure
      PlaceOSDirectSpec.restore_tokens(user.id.not_nil!, previous)
    end

    directory_requests.should eq(0)
  end

  describe "#availability" do
    it "returns a documented empty response when there are no calendars to check" do
      start = Time.utc(2021, 3, 15, 10).to_unix
      finish = Time.utc(2021, 3, 15, 11).to_unix
      route = "#{CALENDARS_BASE}/availability"
      response = client.get("#{route}?period_start=#{start}&period_end=#{finish}", headers: headers)
      response.status_code.should eq(204)
      response.body.should be_empty

      document = AC::OpenAPI.generate_open_api_docs({} of String => AC::OpenAPI::KlassDoc, title: "Staff API", version: "v1")
      responses = document[:paths][route].get.not_nil!.responses
      responses["204"].content.should be_nil
      responses["200"].content.not_nil!["application/json"].schema["type"].should eq("array")
    end

    # a room's resource calendar passed via `calendars` (not `system_ids`) resolves to its
    # system from our own registry -- WITHOUT a calendar-provider round trip. The calendars
    # list endpoint is deliberately not stubbed: if it were called, WebMock would raise.
    it "resolves a room passed via calendars to its system without calling the provider" do
      WebMock.stub(:post, "https://login.microsoftonline.com/bb89674a-238b-4b7d-91ec-6bebad83553a/oauth2/v2.0/token")
        .to_return(body: File.read("./spec/fixtures/tokens/o365_token.json"))
      WebMock.stub(:post, "https://graph.microsoft.com/v1.0/users/dev%40acaprojects.onmicrosoft.com/calendar/getSchedule")
        .to_return(body: File.read("./spec/fixtures/events/o365/get_schedule_avail.json"))
      SystemsHelper.load_fixture("systemJ.json") # sys-rJQQlR4Cn7 => room1@example.com

      # period 12:00-13:00 UTC does not overlap the room's only busy slot (10:00-10:30)
      time = Time.utc(2019, 3, 15, 12).to_unix
      time2 = Time.utc(2019, 3, 15, 13).to_unix
      route = "#{CALENDARS_BASE}/availability?calendars=room1@example.com&period_start=#{time}&period_end=#{time2}"

      body = JSON.parse(client.get(route, headers: headers).body).as_a
      body.size.should eq(1)
      body.first["id"].should eq("room1@example.com")
      body.first["system"]["id"].should eq("sys-rJQQlR4Cn7")
    end

    it "should not return a calendar if it is busy at given time" do
      CalendarsHelper.stub_cal_endpoints
      time = Time.utc(2019, 3, 15, 10).to_unix
      time2 = Time.utc(2019, 3, 15, 11).to_unix
      route = "#{CALENDARS_BASE}?calendars=dev@acaprojects.com&period_start=#{time}&period_end=#{time2}&system_ids=sys-rJQQlR4Cn7,sys-rHQQlR4Cn7"

      body = JSON.parse(client.get(route, headers: headers).body)
      body.to_s.includes?("room1@example.com").should be_false
    end

    it "should not return a calendar if it is busy some of the given time" do
      CalendarsHelper.stub_cal_endpoints
      time = Time.utc(2020, 3, 15, 10).to_unix
      time2 = Time.utc(2020, 3, 15, 12).to_unix
      route = "#{CALENDARS_BASE}?calendars=dev@acaprojects.com&period_start=#{time}&period_end=#{time2}&system_ids=sys-rJQQlR4Cn7,sys-rHQQlR4Cn7"
      body = JSON.parse(client.get(route, headers: headers).body)
      body.to_s.includes?("room2@example.com").should be_false
    end

    it "should return list of available calendars" do
      CalendarsHelper.stub_cal_endpoints
      time = Time.utc(2021, 3, 15, 10).to_unix
      time2 = Time.utc(2021, 3, 15, 11).to_unix
      route = "#{CALENDARS_BASE}/availability?calendars=dev@acaprojects.com&period_start=#{time}&period_end=#{time2}&system_ids=sys-rJQQlR4Cn7,sys-rHQQlR4Cn7"
      body = JSON.parse(client.get(route, headers: headers).body)
      body.should eq(CalendarsHelper.calendar_list_output)
    end
  end

  it "#free_busy should return free busy data of calendars" do
    WebMock.stub(:get, "https://graph.microsoft.com/v1.0/users/dev%40acaprojects.onmicrosoft.com/calendars")
      .to_return(body: File.read("./spec/fixtures/calendars/o365/show.json"))
    SystemsHelper.load_fixture("systems.json", zones: ["zone-EzcsmWbvUG6"])
    WebMock.stub(:post, "https://graph.microsoft.com/v1.0/users/dev%40acaprojects.onmicrosoft.com/calendar/getSchedule")
      .to_return(body: File.read("./spec/fixtures/events/o365/get_schedule.json"))
    WebMock.stub(:post, "https://login.microsoftonline.com/bb89674a-238b-4b7d-91ec-6bebad83553a/oauth2/v2.0/token")
      .to_return(body: File.read("./spec/fixtures/tokens/o365_token.json"))

    # looking at the mock data this should return all events but two that are outside the period
    tz = Time::Location.load("America/Los_Angeles")
    now = Time.parse("2019-03-15T12:00:00", "%Y-%m-%dT%H:%M:%S", tz).to_unix
    later = Time.parse("2019-03-15T13:30:00", "%Y-%m-%dT%H:%M:%S", tz).to_unix
    route = "#{CALENDARS_BASE}/free_busy?calendars=dev@acaprojects.com&period_start=#{now}&period_end=#{later}&zone_ids=zone-EzcsmWbvUG6"

    response = client.get(route, headers: headers)
    body = JSON.parse(response.body).as_a
    body.should eq(CalendarsHelper.free_busy_output)
  end

  it "#free_busy retries Azure B2B guests by directory id, addressing their schedule by UPN" do
    guest_email = "will@place.technology"
    guest_upn = "will_place.technology#EXT#@0cbfs.onmicrosoft.com"
    guest_id = "8f5c0f2e-4a7d-4f6e-9b1c-3d2e1f0a9b8c"
    guest_headers = Mock::Headers.office365_normal_user(guest_email)
    schedule_requests = [] of Tuple(String, Array(String))

    WebMock.stub(:post, "https://login.microsoftonline.com/bb89674a-238b-4b7d-91ec-6bebad83553a/oauth2/v2.0/token")
      .to_return(body: File.read("./spec/fixtures/tokens/o365_token.json"))
    WebMock.stub(:get, /^https:\/\/graph\.microsoft\.com\/v1\.0\/users\?.*/)
      .to_return(body: %({"value":[{"id":"#{guest_id}","userPrincipalName":"#{guest_upn}","mail":"#{guest_email}","displayName":"Will","businessPhones":[],"contacts":[]}]}))
    WebMock.stub(:get, /^https:\/\/graph\.microsoft\.com\/v1\.0\/users\/[^\/]+\/calendars/)
      .to_return do |request|
        if request.resource.to_s.includes?(guest_id)
          HTTP::Client::Response.new(200, body: %({"value":[{"id":"guest-calendar","name":"Calendar","canEdit":true,"isDefaultCalendar":true,"owner":{"name":"Will","address":"#{guest_upn}"}}]}))
        else
          HTTP::Client::Response.new(400, body: %({"error":{"code":"ErrorInvalidUser","message":"The requested user '#{guest_email}' is invalid."}}))
        end
      end
    WebMock.stub(:post, /^https:\/\/graph\.microsoft\.com\/v1\.0\/users\/[^\/]+\/calendar\/getSchedule/)
      .to_return do |request|
        resource = request.resource.to_s
        schedules = JSON.parse(request.body.try(&.gets_to_end) || "{}")["schedules"].as_a.map(&.as_s)
        schedule_requests << {resource, schedules}
        if resource.includes?(guest_id)
          HTTP::Client::Response.new(200, body: {value: schedules.map { |id| {scheduleId: id, scheduleItems: [] of String} }}.to_json)
        else
          HTTP::Client::Response.new(400, body: %({"error":{"code":"ErrorInvalidUser","message":"The requested user '#{guest_email}' is invalid."}}))
        end
      end

    now = 1.hour.from_now.to_unix
    later = 2.hours.from_now.to_unix
    response = client.get("#{CALENDARS_BASE}/free_busy?calendars=#{guest_email}&period_start=#{now}&period_end=#{later}", headers: guest_headers)
    response.status_code.should eq(200)
    JSON.parse(response.body).as_a.map(&.["id"].as_s).should eq [guest_email]

    # the mailbox in the URL is the directory object, schedules are SMTP addresses
    resource, schedules = schedule_requests.last
    resource.includes?(guest_id).should be_true
    schedules.should eq [guest_upn.downcase]
  end

  it "#free_busy uses /me for a delegated current user instead of looking them up" do
    email = "willeeee@gmail.com"
    guest_headers = Mock::Headers.office365_normal_user(email)
    user = Mock::Token.generate_normal_auth_user(email)
    previous = PlaceOSDirectSpec.set_tokens(user, "delegated-#{Random::Secure.hex(8)}")
    directory_requests = 0
    schedule_requests = [] of Tuple(String, Array(String))

    WebMock.stub(:get, /^https:\/\/graph\.microsoft\.com\/v1\.0\/users\?.*/)
      .to_return do |_request|
        directory_requests += 1
        HTTP::Client::Response.new(200, body: %({"value":[]}))
      end
    WebMock.stub(:post, /^https:\/\/graph\.microsoft\.com\/v1\.0\/(me|users\/[^\/]+)\/calendar\/getSchedule/)
      .to_return do |request|
        schedules = JSON.parse(request.body.try(&.gets_to_end) || "{}")["schedules"].as_a.map(&.as_s)
        schedule_requests << {request.resource.to_s, schedules}
        HTTP::Client::Response.new(200, body: {value: schedules.map { |id| {scheduleId: id, scheduleItems: [] of String} }}.to_json)
      end

    now = 1.hour.from_now.to_unix
    later = 2.hours.from_now.to_unix
    begin
      PlaceOSDirectSpec.with_delegated_tenant do
        response = client.get("#{CALENDARS_BASE}/free_busy?calendars=#{email},room@example.com&period_start=#{now}&period_end=#{later}", headers: guest_headers)
        response.status_code.should eq(200)
        JSON.parse(response.body).as_a.map(&.["id"].as_s).sort!.should eq [email, "room@example.com"].sort!
      end
    ensure
      PlaceOSDirectSpec.restore_tokens(user.id.not_nil!, previous)
    end

    directory_requests.should eq(0)
    schedule_requests.map(&.[0]).should eq ["/v1.0/me/calendar/getSchedule"]
    schedule_requests.first[1].sort.should eq [email, "room@example.com"].sort!
  end

  it "#free_busy request with a duration < 30mins" do
    WebMock.stub(:get, "https://graph.microsoft.com/v1.0/users/dev%40acaprojects.onmicrosoft.com/calendars")
      .to_return(body: File.read("./spec/fixtures/calendars/o365/show.json"))
    SystemsHelper.load_fixture("systems.json", zones: ["zone-EzcsmWbvUG6"])
    WebMock.stub(:post, "https://graph.microsoft.com/v1.0/users/dev%40acaprojects.onmicrosoft.com/calendar/getSchedule")
      .to_return(body: File.read("./spec/fixtures/events/o365/get_schedule.json"))
    WebMock.stub(:post, "https://login.microsoftonline.com/bb89674a-238b-4b7d-91ec-6bebad83553a/oauth2/v2.0/token")
      .to_return(body: File.read("./spec/fixtures/tokens/o365_token.json"))

    # this should return only two events
    tz = Time::Location.load("America/Los_Angeles")
    now = Time.parse("2019-03-15T12:00:00", "%Y-%m-%dT%H:%M:%S", tz).to_unix
    later = Time.parse("2019-03-15T12:15:00", "%Y-%m-%dT%H:%M:%S", tz).to_unix

    route = "#{CALENDARS_BASE}/free_busy?calendars=dev@acaprojects.com&period_start=#{now}&period_end=#{later}&zone_ids=zone-EzcsmWbvUG6"
    response = client.get(route, headers: headers)
    response.status_code.should eq 200
    body = JSON.parse(response.body).as_a
    body.should eq(CalendarsHelper.free_busy_output_15min)
  end

  it "#free_busy should not allow an interval of less than 5 minutes" do
    WebMock.stub(:get, "https://graph.microsoft.com/v1.0/users/dev%40acaprojects.onmicrosoft.com/calendars")
      .to_return(body: File.read("./spec/fixtures/calendars/o365/show.json"))
    SystemsHelper.load_fixture("systems.json", zones: ["zone-EzcsmWbvUG6"])
    WebMock.stub(:post, "https://graph.microsoft.com/v1.0/users/dev%40acaprojects.onmicrosoft.com/calendar/getSchedule")
      .to_return(body: File.read("./spec/fixtures/events/o365/get_schedule.json"))
    WebMock.stub(:post, "https://login.microsoftonline.com/bb89674a-238b-4b7d-91ec-6bebad83553a/oauth2/v2.0/token")
      .to_return(body: File.read("./spec/fixtures/tokens/o365_token.json"))

    tz = Time::Location.load("America/Los_Angeles")
    now = Time.parse("2019-03-15T12:00:00", "%Y-%m-%dT%H:%M:%S", tz).to_unix
    later = Time.parse("2019-03-15T12:04:00", "%Y-%m-%dT%H:%M:%S", tz).to_unix
    route = "#{CALENDARS_BASE}/free_busy?calendars=dev@acaprojects.com&period_start=#{now}&period_end=#{later}&zone_ids=zone-EzcsmWbvUG6"
    response = client.get(route, headers: headers)
    response.status_code.should eq(400)
    response.body.should contain("period_end")
  end

  describe "#check_permission" do
    it "should return owner role when checking own calendar" do
      WebMock.stub(:post, "https://login.microsoftonline.com/bb89674a-238b-4b7d-91ec-6bebad83553a/oauth2/v2.0/token")
        .to_return(body: File.read("./spec/fixtures/tokens/o365_token.json"))

      route = "#{CALENDARS_BASE}/dev@acaprojects.onmicrosoft.com/permission"
      response = client.get(route, headers: headers)
      response.status_code.should eq(200)

      body = JSON.parse(response.body)
      body["can_edit"].should eq(true)
    end

    it "should return write access when user has write permission" do
      WebMock.stub(:post, "https://login.microsoftonline.com/bb89674a-238b-4b7d-91ec-6bebad83553a/oauth2/v2.0/token")
        .to_return(body: File.read("./spec/fixtures/tokens/o365_token.json"))
      WebMock.stub(:get, "https://graph.microsoft.com/v1.0/users/pradeep%40domain.com/calendar")
        .to_return(body: File.read("./spec/fixtures/calendars/o365/calendar_permissions_write_access.json"))

      route = "#{CALENDARS_BASE}/pradeep@domain.com/permission"
      response = client.get(route, headers: headers)
      response.status_code.should eq(200)

      body = JSON.parse(response.body)
      body["can_edit"].should eq(true)
    end

    it "should return no access when user is not in permissions list" do
      WebMock.stub(:post, "https://login.microsoftonline.com/bb89674a-238b-4b7d-91ec-6bebad83553a/oauth2/v2.0/token")
        .to_return(body: File.read("./spec/fixtures/tokens/o365_token.json"))
      WebMock.stub(:get, "https://graph.microsoft.com/v1.0/users/pradeep%40domain.com/calendar")
        .to_return(status: 404, body: File.read("./spec/fixtures/calendars/o365/calendar_permissions_no_access.json"))

      route = "#{CALENDARS_BASE}/pradeep@domain.com/permission"
      response = client.get(route, headers: headers)
      response.status_code.should eq(404)
    end
  end
end

CALENDARS_BASE = Calendars.base_route

module CalendarsHelper
  extend self

  # how a system is serialised in a response
  def system_json(id : String) : JSON::Any
    JSON.parse(PlaceOS::Model::ControlSystem.find!(id).to_json)
  end

  def calendar_list_output
    [{"id" => "dev@acaprojects.com"},
     {"id" => "room1@example.com", "system" => system_json("sys-rJQQlR4Cn7")},
     {"id" => "room2@example.com", "system" => system_json("sys-rHQQlR4Cn7")}]
  end

  def free_busy_output
    [{"id" => "jon@example.com", "availability" => [{"status" => "busy", "starts_at" => 1552676400, "ends_at" => 1552683600, "timezone" => "America/Los_Angeles"}]},
     {"id" => "room1@example.com", "system" => system_json("sys-rJQQlR4Cn7"), "availability" => [{"status" => "busy", "starts_at" => 1552676400, "ends_at" => 1552683600, "timezone" => "America/Los_Angeles"}, {"status" => "busy", "starts_at" => 1552676400, "ends_at" => 1552680000, "timezone" => "America/Los_Angeles"}, {"status" => "busy", "starts_at" => 1552680000, "ends_at" => 1552683600, "timezone" => "America/Los_Angeles"}]}]
  end

  def free_busy_output_15min
    [{"id" => "jon@example.com", "availability" => [{"status" => "busy", "starts_at" => 1552676400, "ends_at" => 1552683600, "timezone" => "America/Los_Angeles"}]},
     {"id" => "room1@example.com", "system" => system_json("sys-rJQQlR4Cn7"), "availability" => [{"status" => "busy", "starts_at" => 1552676400, "ends_at" => 1552683600, "timezone" => "America/Los_Angeles"}, {"status" => "busy", "starts_at" => 1552676400, "ends_at" => 1552680000, "timezone" => "America/Los_Angeles"}]}]
  end

  def stub_cal_endpoints
    WebMock.stub(:post, "https://login.microsoftonline.com/bb89674a-238b-4b7d-91ec-6bebad83553a/oauth2/v2.0/token")
      .to_return(body: File.read("./spec/fixtures/tokens/o365_token.json"))
    WebMock.stub(:get, "https://graph.microsoft.com/v1.0/users/dev%40acaprojects.onmicrosoft.com/calendars")
      .to_return(body: File.read("./spec/fixtures/calendars/o365/show.json"))
    WebMock.stub(:post, "https://graph.microsoft.com/v1.0/users/dev%40acaprojects.onmicrosoft.com/calendar/getSchedule")
      .to_return(body: File.read("./spec/fixtures/events/o365/get_schedule_avail.json"))

    SystemsHelper.load_fixture("systemJ.json")
    SystemsHelper.load_fixture("systemH.json")

    WebMock.stub(:post, "https://graph.microsoft.com/v1.0/users/dev%40acaprojects.onmicrosoft.com/calendar/events")
      .to_return(body: File.read("./spec/fixtures/events/o365/create.json"))
    WebMock.stub(:get, "https://graph.microsoft.com/v1.0/users/dev@acaprojects.com/calendar/events/AAMkADE3YmQxMGQ2LTRmZDgtNDljYy1hNDg1LWM0NzFmMGI0ZTQ3YgBGAAAAAADFYQb3DJ_xSJHh14kbXHWhBwB08dwEuoS_QYSBDzuv558sAAAAAAENAAB08dwEuoS_QYSBDzuv558sAACGVOwUAAA=")
      .to_return(body: File.read("./spec/fixtures/events/o365/create.json"))
    WebMock.stub(:patch, "https://graph.microsoft.com/v1.0/users/dev%40acaprojects.onmicrosoft.com/calendar/events/")
      .to_return(body: File.read("./spec/fixtures/events/o365/update.json"))
  end
end
