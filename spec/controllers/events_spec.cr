require "../spec_helper"
require "./helpers/event_helper"
require "./helpers/guest_helper"

EVENTS_BASE = Events.base_route

describe Events, tags: ["event"] do
  before_each do
    EventMetadata.truncate
    Guest.truncate
    Attendee.truncate
    EventsHelper.stub_event_tokens
  end

  client = AC::SpecHelper.client
  headers = Mock::Headers.office365_guest

  describe "#index" do
    it "#index should return a list of events with metadata" do
      WebMock.stub(:get, "https://graph.microsoft.com/v1.0/users/dev%40acaprojects.com/calendar?")
        .to_return(body: File.read("./spec/fixtures/calendars/o365/show.json"))
      SystemsHelper.load_fixture("systems.json", zones: ["z1"])
      WebMock.stub(:post, "https://graph.microsoft.com/v1.0/%24batch")
        .to_return(body: File.read("./spec/fixtures/events/o365/batch_index.json"))

      tenant = get_tenant
      event = EventMetadatasHelper.create_event(tenant.id)

      body = JSON.parse(client.get("#{EVENTS_BASE}?zone_ids=z1&period_start=#{event.event_start}&period_end=#{event.event_end}", headers: headers).body).as_a

      body.includes?(event.system_id)
      body.includes?(%("host" => "#{event.host_email}"))
      body.includes?(%("id" => "#{event.system_id}"))
      body.includes?(%("extension_data" => {#{event.ext_data}}))
    end

    it "#index retries Azure B2B guests using their tenant-local directory account" do
      guest_email = "will@place.technology"
      guest_upn = "will_place.technology#EXT#@0cbfs.onmicrosoft.com"
      guest_id = "8f5c0f2e-4a7d-4f6e-9b1c-3d2e1f0a9b8c"
      guest_headers = Mock::Headers.office365_normal_user(guest_email)
      calendar_requests = [] of String
      batch_requests = [] of String

      WebMock.stub(:post, "https://login.microsoftonline.com/bb89674a-238b-4b7d-91ec-6bebad83553a/oauth2/v2.0/token")
        .to_return(body: File.read("./spec/fixtures/tokens/o365_token.json"))
      WebMock.stub(:get, /^https:\/\/graph\.microsoft\.com\/v1\.0\/users\?.*/)
        .to_return(body: %({"value":[{"id":"#{guest_id}","userPrincipalName":"#{guest_upn}","mail":"#{guest_email}","displayName":"Will","businessPhones":[],"contacts":[]}]}))
      WebMock.stub(:get, /^https:\/\/graph\.microsoft\.com\/v1\.0\/users\/[^\/]+\/calendars/)
        .to_return do |request|
          calendar_requests << request.resource.to_s
          resource = request.resource.to_s
          if calendar_requests.size == 1 || resource.includes?(URI.encode_path(guest_upn.downcase))
            HTTP::Client::Response.new(400, body: %({"error":{"code":"ErrorInvalidUser","message":"The requested user '#{guest_email}' is invalid."}}))
          else
            HTTP::Client::Response.new(200, body: %({"value":[{"id":"guest-calendar","name":"Calendar","canEdit":true,"isDefaultCalendar":true,"owner":{"name":"Will","address":"#{guest_upn}"}}]}))
          end
        end
      WebMock.stub(:post, "https://graph.microsoft.com/v1.0/%24batch")
        .to_return do |request|
          body = request.body.try(&.gets_to_end).to_s
          batch_requests << body
          if batch_requests.size == 1
            HTTP::Client::Response.new(200, body: %({"responses":[{"id":0,"status":400,"body":{"error":{"code":"ErrorInvalidUser","message":"The requested user '#{guest_email}' is invalid."}}}]}))
          else
            HTTP::Client::Response.new(200, body: File.read("./spec/fixtures/events/o365/batch_index.json"))
          end
        end

      now = 1.minutes.from_now.to_unix
      later = 80.minutes.from_now.to_unix
      response = client.get("#{EVENTS_BASE}/?calendars=#{guest_email}&period_start=#{now}&period_end=#{later}", headers: guest_headers)

      response.status_code.should eq(200)
      JSON.parse(response.body).as_a.should_not be_empty
      calendar_requests.size.should eq(2)
      batch_requests.size.should eq(2)
      batch_requests.last.includes?(guest_id).should be_true
    end

    it "#index uses /me for a delegated current user's own calendar" do
      email = "willeeee@gmail.com"
      guest_headers = Mock::Headers.office365_normal_user(email)
      user = Mock::Token.generate_normal_auth_user(email)
      previous = PlaceOSDirectSpec.set_tokens(user, "delegated-#{Random::Secure.hex(8)}")
      directory_requests = 0
      batch_requests = [] of String

      WebMock.stub(:get, /^https:\/\/graph\.microsoft\.com\/v1\.0\/users\?.*/)
        .to_return do |_request|
          directory_requests += 1
          HTTP::Client::Response.new(200, body: %({"value":[]}))
        end
      WebMock.stub(:post, "https://graph.microsoft.com/v1.0/%24batch")
        .to_return do |request|
          batch_requests << request.body.try(&.gets_to_end).to_s
          HTTP::Client::Response.new(200, body: %({"responses":[{"id":0,"status":200,"body":{"value":[]}}]}))
        end

      now = 1.minutes.from_now.to_unix
      later = 80.minutes.from_now.to_unix
      begin
        PlaceOSDirectSpec.with_delegated_tenant do
          response = client.get("#{EVENTS_BASE}/?period_start=#{now}&period_end=#{later}", headers: guest_headers)
          response.status_code.should eq(200)
          JSON.parse(response.body).as_a.should be_empty
        end
      ensure
        PlaceOSDirectSpec.restore_tokens(user.id.not_nil!, previous)
      end

      directory_requests.should eq(0)
      batch_requests.size.should eq(1)
      batch_requests.first.includes?("/me/calendar/calendarView").should be_true
      batch_requests.first.includes?("/users/").should be_false
    end

    it "#show reports the delegated current user's mailbox for an event requested through /me" do
      email = "willeeee@gmail.com"
      guest_headers = Mock::Headers.office365_normal_user(email)
      user = Mock::Token.generate_normal_auth_user(email)
      previous = PlaceOSDirectSpec.set_tokens(user, "delegated-#{Random::Secure.hex(8)}")
      event_requests = [] of String

      WebMock.stub(:get, /^https:\/\/graph\.microsoft\.com\/v1\.0\/(me|users\/[^\/]+)\/calendar\/events\/.*/)
        .to_return do |request|
          event_requests << request.resource.to_s
          HTTP::Client::Response.new(200, body: File.read("./spec/fixtures/events/o365/generic_event.json"))
        end

      begin
        PlaceOSDirectSpec.with_delegated_tenant do
          response = client.get("#{EVENTS_BASE}/event-1234?calendar=#{email}", headers: guest_headers)
          response.status_code.should eq(200)
          # Graph event ids are specific to a mailbox, so the frontend needs to know which one
          JSON.parse(response.body)["mailbox"].as_s.should eq(email)
        end
      ensure
        PlaceOSDirectSpec.restore_tokens(user.id.not_nil!, previous)
      end

      event_requests.should_not be_empty
      event_requests.all?(&.starts_with?("/v1.0/me/calendar/events/")).should be_true
    end

    it "#index treats a delegated B2B guest without an Exchange mailbox as empty" do
      email = "willeeee@gmail.com"
      guest_headers = Mock::Headers.office365_normal_user(email)
      user = Mock::Token.generate_normal_auth_user(email)
      previous = PlaceOSDirectSpec.set_tokens(user, "delegated-#{Random::Secure.hex(8)}")
      directory_requests = 0
      batch_requests = [] of String

      WebMock.stub(:get, /^https:\/\/graph\.microsoft\.com\/v1\.0\/users\?.*/)
        .to_return do |_request|
          directory_requests += 1
          HTTP::Client::Response.new(200, body: %({"value":[]}))
        end
      WebMock.stub(:post, "https://graph.microsoft.com/v1.0/%24batch")
        .to_return do |request|
          batch_requests << request.body.try(&.gets_to_end).to_s
          HTTP::Client::Response.new(200, body: %({"responses":[{"id":0,"status":404,"body":{"error":{"code":"MailboxNotEnabledForRESTAPI","message":"The mailbox is either inactive, soft-deleted, or is hosted on-premise."}}}]}))
        end

      now = 1.minutes.from_now.to_unix
      later = 80.minutes.from_now.to_unix
      begin
        PlaceOSDirectSpec.with_delegated_tenant do
          response = client.get("#{EVENTS_BASE}/?period_start=#{now}&period_end=#{later}", headers: guest_headers)
          response.status_code.should eq(200)
          response.headers["X-Calendar-Errors"]?.should be_nil
          JSON.parse(response.body).as_a.should be_empty
        end
      ensure
        PlaceOSDirectSpec.restore_tokens(user.id.not_nil!, previous)
      end

      directory_requests.should eq(0)
      batch_requests.size.should eq(1)
      batch_requests.first.includes?("/me/calendar/calendarView").should be_true
    end

    it "metadata extension endpoint should filter by extension data" do
      WebMock.stub(:post, "https://graph.microsoft.com/v1.0/%24batch")
        .to_return(body: File.read("./spec/fixtures/events/o365/batch_index.json"))

      tenant = get_tenant

      matching = EventMetadatasHelper.create_event(
        tenant.id,
        host: "red@example.com",
        ext_data: JSON.parse(%({"colour":"blue"})),
      )
      EventMetadatasHelper.create_event(tenant.id)
      EventMetadatasHelper.create_event(tenant.id, ext_data: JSON.parse(%({"colour":"red"})))

      field_name = "colour"
      value = "blue"
      response = client.get("#{EVENTS_BASE}/extension_metadata?field_name=#{field_name}&value=#{value}", headers: headers)
      response.status_code.should eq 200

      events = JSON.parse(response.body).as_a
      events.map(&.["event_id"].as_s).should eq [matching.event_id]
      events.first["ext_data"][field_name].as_s.should eq value
    end

    it "#index should return a list of events with metadata of master event if event in list is an occurrence" do
      WebMock.stub(:get, "https://graph.microsoft.com/v1.0/users/dev%40acaprojects.com/calendar?")
        .to_return(body: File.read("./spec/fixtures/calendars/o365/show.json"))
      WebMock.stub(:post, "https://graph.microsoft.com/v1.0/%24batch")
        .to_return(body: File.read("./spec/fixtures/events/o365/batch_index_with_recurring_event.json"))

      now = 1.minutes.from_now.to_unix
      later = 80.minutes.from_now.to_unix
      master_event_id = "AAMkADE3YmQxMGQ2LTRmZDgtNDljYy1hNDg1LWM0NzFmMGI0ZTQ3YgBGAAAAAADFYQb3DJ_xSJHh14kbXHWhBwB08dwEuoS_QYSBDzuv558sAAAAAAENAAB08dwEuoS_QYSBDzuv558sAAB8_ORMAAA="

      tenant = get_tenant
      5.times { EventMetadatasHelper.create_event(tenant.id) }

      body = client.get("#{EVENTS_BASE}/?period_start=#{now}&period_end=#{later}", headers: headers).body
      body.includes?(%("recurring_master_id": "#{master_event_id}"))
    end

    it "#index should skip events with missing ical_uid and return the rest" do
      WebMock.stub(:get, "https://graph.microsoft.com/v1.0/users/dev%40acaprojects.com/calendar?")
        .to_return(body: File.read("./spec/fixtures/calendars/o365/show.json"))
      WebMock.stub(:post, "https://graph.microsoft.com/v1.0/%24batch")
        .to_return(body: File.read("./spec/fixtures/events/o365/batch_index_missing_ical_uid.json"))

      now = 1.minutes.from_now.to_unix
      later = 80.minutes.from_now.to_unix

      body = JSON.parse(client.get("#{EVENTS_BASE}/?period_start=#{now}&period_end=#{later}", headers: headers).body).as_a

      # The event with ical_uid should be returned
      body.size.should eq(1)
      body.first["title"].as_s.should eq("Event with ical_uid")
    end

    it "#index should return a list of events with the most detailed metadata" do
      WebMock.stub(:get, "https://graph.microsoft.com/v1.0/users/dev%40acaprojects.onmicrosoft.com/calendars")
        .to_return(body: File.read("./spec/fixtures/calendars/o365/show.json"))

      SystemsHelper.load_fixture("systems.json", zones: ["z1"])
      WebMock.stub(:post, "https://graph.microsoft.com/v1.0/%24batch")
        .to_return(body: File.read("./spec/fixtures/events/o365/batch_index.json"))

      # from ./spec/fixtures/events/o365/batch_index.json
      ical_uid = "040000008200E00074C5B7101A82E008000000008CD0441F4E7FD60100000000000000001000000087A54520ECE5BD4AA552D826F3718E7F"
      event_id = "AAMkADE3YmQxMGQ2LTRmZDgtNDljYy1hNDg1LWM0NzFmMGI0ZTQ3YgBGAAAAAADFYQb3DJ_xSJHh14kbXHWhBwB08dwEuoS_QYSBDzuv558sAAAAAAENAAB08dwEuoS_QYSBDzuv558sAAB8_ORMAAA="

      tenant = get_tenant
      event_calendar = "room1@example.com"
      event_start = Random.new.rand(5..19).minutes.from_now.to_unix
      event_end = Random.new.rand(25..79).minutes.from_now.to_unix

      # 3 metadata records are created for shared events.
      # 1. with no extension data
      # 2. with extension data
      # 3. with no extension data but with a different room email

      metadata = EventMetadatasHelper.create_event(
        tenant_id: tenant.id,
        id: event_id,
        event_start: event_start,
        event_end: event_end,
        room_email: event_calendar,
        ext_data: nil,
        ical_uid: ical_uid
      )

      metadata_with_ext_data = EventMetadatasHelper.create_event(
        tenant_id: tenant.id,
        id: event_id,
        event_start: event_start,
        event_end: event_end,
        system_id: metadata.system_id,
        room_email: event_calendar,
        host: metadata.host_email,
        ext_data: JSON.parse(%({"shared_event": true, "attendance_type": "ONSITE"})),
        ical_uid: ical_uid,
        permission: metadata.permission
      )

      metadata_room_calendar = EventMetadatasHelper.create_event(
        tenant_id: tenant.id,
        id: event_id,
        event_start: event_start,
        event_end: event_end,
        system_id: metadata.system_id,
        room_email: "room2@example.com",
        host: metadata.host_email,
        ext_data: nil,
        ical_uid: ical_uid,
        permission: metadata.permission
      )

      body = JSON.parse(client.get("#{EVENTS_BASE}?zone_ids=z1&period_start=#{event_start}&period_end=#{event_end}", headers: headers).body).as_a

      body.size.should eq(1)
      body.first["ical_uid"].should eq(ical_uid)
      body.first["extension_data"].should eq(JSON.parse(%({"shared_event": true, "attendance_type": "ONSITE"})))
    end
  end

  describe "#create" do
    before_each do
      EventsHelper.stub_create_endpoints
    end

    it "with attendees and extension data" do
      WebMock.stub(:get, "https://graph.microsoft.com/v1.0/users/dev@acaprojects.com/calendar/events/AAMkADE3YmQxMGQ2LTRmZDgtNDljYy1hNDg1LWM0NzFmMGI0ZTQ3YgBGAAAAAADFYQb3DJ_xSJHh14kbXHWhBwB08dwEuoS_QYSBDzuv558sAAAAAAENAAB08dwEuoS_QYSBDzuv558sAACGVOwUAAA=")
        .to_return(body: File.read("./spec/fixtures/events/o365/create.json"))
      WebMock.stub(:patch, "https://graph.microsoft.com/v1.0/users/dev%40acaprojects.onmicrosoft.com/calendar/events/")
        .to_return(body: File.read("./spec/fixtures/events/o365/update.json"))
      WebMock.stub(:get, "https://graph.microsoft.com/v1.0/users/dev%40acaprojects.com/calendars")
        .to_return(body: File.read("./spec/fixtures/calendars/o365/show.json"))

      req_body = EventsHelper.create_event_input

      tenant = get_tenant
      event = EventMetadatasHelper.create_event(tenant.id)
      created_event = client.post(EVENTS_BASE, headers: headers, body: req_body).body
      created_event.includes?(%("event_start": #{event.event_start}))

      # Should have created metadata record
      evt_meta = EventMetadata.find_by(event_id: JSON.parse(created_event)["id"].as_s)
      evt_meta.event_start.should eq(1598503500)
      evt_meta.event_end.should eq(1598507160)
      evt_meta.system_id.should eq("sys-rJQQlR4Cn7")
      evt_meta.host_email.should eq("dev@acaprojects.onmicrosoft.com")
      evt_meta.ext_data.not_nil!.as_h.should eq({"foo" => "bar"})

      # Should have created attendees records
      # 2 guests + 1 host
      evt_meta.attendees.count.should eq(2)

      # Should have created guests records
      guests = evt_meta.attendees.map(&.guest.not_nil!)
      guests.map(&.name).should eq(["John", "dev@acaprojects.onmicrosoft.com"])
      guests.compact_map(&.email).should eq(["jon@example.com", "dev@acaprojects.onmicrosoft.com"])
      guests.compact_map(&.preferred_name).should eq(["Jon"])
      guests.compact_map(&.phone).should eq(["012334446"])
      guests.compact_map(&.organisation).should eq(["Google inc"])
      guests.compact_map(&.notes).should eq(["some notes"])
      guests.compact_map(&.photo).should eq(["http://example.com/first.jpg"])
      guests.compact_map(&.extension_data).should eq([{"fizz" => "buzz"}, {} of String => String?])
    end

    # PPT-2294: External attendee name should be preserved from input, not replaced with email from calendar API
    it "returns external attendee name from guest record when calendar API returns email as name" do
      # Use fixture where calendar API returns email as name for external attendees
      WebMock.stub(:post, "https://graph.microsoft.com/v1.0/users/dev%40acaprojects.onmicrosoft.com/calendar/events")
        .to_return(body: File.read("./spec/fixtures/events/o365/create_external_attendee_email_as_name.json"))
      WebMock.stub(:get, "https://graph.microsoft.com/v1.0/users/dev@acaprojects.com/calendar/events/AAMkADE3YmQxMGQ2LTRmZDgtNDljYy1hNDg1LWM0NzFmMGI0ZTQ3YgBGAAAAAADFYQb3DJ_xSJHh14kbXHWhBwB08dwEuoS_QYSBDzuv558sAAAAAAENAAB08dwEuoS_QYSBDzuv558sAACGVOwUAAA=")
        .to_return(body: File.read("./spec/fixtures/events/o365/create_external_attendee_email_as_name.json"))
      WebMock.stub(:patch, "https://graph.microsoft.com/v1.0/users/dev%40acaprojects.onmicrosoft.com/calendar/events/")
        .to_return(body: File.read("./spec/fixtures/events/o365/update.json"))
      WebMock.stub(:get, "https://graph.microsoft.com/v1.0/users/dev%40acaprojects.com/calendars")
        .to_return(body: File.read("./spec/fixtures/calendars/o365/show.json"))

      req_body = EventsHelper.create_event_input

      tenant = get_tenant
      EventMetadatasHelper.create_event(tenant.id)
      response = client.post(EVENTS_BASE, headers: headers, body: req_body)
      created_event = JSON.parse(response.body)

      # Find the external attendee (jon@example.com) in the response
      attendees = created_event["attendees"].as_a
      external_attendee = attendees.find { |a| a["email"].as_s == "jon@example.com" }

      # The name should be "John" (from input/guest record), not "jon@example.com" (from calendar API)
      external_attendee.should_not be_nil
      external_attendee.not_nil!["name"].as_s.should eq("John")
    end
  end

  describe "#update" do
    before_each do
      EventsHelper.stub_create_endpoints
    end

    it "for system" do
      WebMock.stub(:post, "https://graph.microsoft.com/v1.0/users/dev%40acaprojects.onmicrosoft.com/calendar/events")
        .to_return(body: File.read("./spec/fixtures/events/o365/create.json"))

      WebMock.stub(:get, "https://graph.microsoft.com/v1.0/users/room1%40example.com/calendar/events/AAMkADE3YmQxMGQ2LTRmZDgtNDljYy1hNDg1LWM0NzFmMGI0ZTQ3YgBGAAAAAADFYQb3DJ_xSJHh14kbXHWhBwB08dwEuoS_QYSBDzuv558sAAAAAAENAAB08dwEuoS_QYSBDzuv558sAACGVOwUAAA%3D")
        .to_return(body: File.read("./spec/fixtures/events/o365/create.json"))

      WebMock.stub(:patch, "https://graph.microsoft.com/v1.0/users/dev%40acaprojects.onmicrosoft.com/calendar/events/AAMkADE3YmQxMGQ2LTRmZDgtNDljYy1hNDg1LWM0NzFmMGI0ZTQ3YgBGAAAAAADFYQb3DJ_xSJHh14kbXHWhBwB08dwEuoS_QYSBDzuv558sAAAAAAENAAB08dwEuoS_QYSBDzuv558sAACGVOwUAAA%3D")
        .to_return(body: File.read("./spec/fixtures/events/o365/update.json"))
      WebMock.stub(:get, "https://graph.microsoft.com/v1.0/users/dev%40acaprojects.com/calendars")
        .to_return(body: File.read("./spec/fixtures/calendars/o365/show.json"))

      # Stub getting the host event
      WebMock.stub(:get, "https://graph.microsoft.com/v1.0/users/dev%40acaprojects.onmicrosoft.com/calendar/calendarView?startDateTime=2020-08-26T14%3A00%3A00-00%3A00&endDateTime=2020-08-27T13%3A59%3A59-00%3A00&%24filter=iCalUId+eq+%27040000008200E00074C5B7101A82E008000000006DE2E3761F8AD6010000000000000000100000009CCCDBB1F09DE74D8B157797D97F6A10%27&%24top=10000")
        .to_return(body: File.read("./spec/fixtures/events/o365/events_query.json"))

      req_body = EventsHelper.create_event_input

      created_event = JSON.parse(client.post(EVENTS_BASE, headers: headers, body: req_body).body).as_h
      created_event_id = created_event["id"].to_s

      WebMock.stub(:get, "https://graph.microsoft.com/v1.0/users/room1%40example.com/calendar/calendarView?startDateTime=2020-08-26T14:00:00-00:00&endDateTime=2020-08-27T13:59:59-00:00&%24filter=iCalUId+eq+%27040000008200E00074C5B7101A82E008000000006DE2E3761F8AD6010000000000000000100000009CCCDBB1F09DE74D8B157797D97F6A10%27&$top=10000")
        .to_return(EventsHelper.event_query_response(created_event_id))

      req_body = EventsHelper.update_event_input
      system_id = "sys-rJQQlR4Cn7"
      updated_event = client.patch("#{EVENTS_BASE}/#{created_event["id"]}?system_id=#{system_id}", headers: headers, body: req_body).body
      updated_event.includes?(%(some updated notes))
      # .should eq(EventsHelper.update_event_output)
      # Should have updated metadata record
      evt_meta = EventMetadata.find_by(event_id: JSON.parse(updated_event)["id"].as_s)
      evt_meta.event_start.should eq(1598504460)
      evt_meta.event_end.should eq(1598508120)

      # Should still have 3 created attendees records
      # 2 guests + 1 host
      evt_meta.attendees.count.should eq(3)

      # Should have updated guests records
      guests = evt_meta.attendees.map(&.guest.not_nil!)
      (guests.map(&.name) - ["Amit", "dev@acaprojects.onmicrosoft.com", "Robert"]).size.should eq(0)
      (guests.compact_map(&.email) - ["amit@redant.com.au", "dev@acaprojects.onmicrosoft.com", "bob@example.com"]).size.should eq(0)
      guests.compact_map(&.preferred_name).should eq(["bob"])
      guests.compact_map(&.phone).should eq(["012333336"])
      guests.compact_map(&.organisation).should eq(["Apple inc"])
      guests.compact_map(&.notes).should eq(["some updated notes"])
      guests.compact_map(&.photo).should eq(["http://example.com/bob.jpg"])
      (guests.compact_map(&.extension_data) - [{"fuzz" => "bizz"}, {} of String => String?, {"buzz" => "fuzz"}]).size.should eq(0)
    end

    pending "extension data for guest" do
      # TODO:: guests should use the dedicated metadata patch method
      WebMock.stub(:get, "https://graph.microsoft.com/v1.0/users/jon@example.com/calendar/events/AAMkADE3YmQxMGQ2LTRmZDgtNDljYy1hNDg1LWM0NzFmMGI0ZTQ3YgBGAAAAAADFYQb3DJ_xSJHh14kbXHWhBwB08dwEuoS_QYSBDzuv558sAAAAAAENAAB08dwEuoS_QYSBDzuv558sAACGVOwUAAA=")
        .to_return(body: File.read("./spec/fixtures/events/o365/create.json"))
      WebMock.stub(:post, "https://graph.microsoft.com/v1.0/users/dev%40acaprojects.onmicrosoft.com/calendar/events")
        .to_return(body: File.read("./spec/fixtures/events/o365/create.json"))

      WebMock.stub(:get, "https://graph.microsoft.com/v1.0/users/room1%40example.com/calendar/events/AAMkADE3YmQxMGQ2LTRmZDgtNDljYy1hNDg1LWM0NzFmMGI0ZTQ3YgBGAAAAAADFYQb3DJ_xSJHh14kbXHWhBwB08dwEuoS_QYSBDzuv558sAAAAAAENAAB08dwEuoS_QYSBDzuv558sAACGVOwUAAA%3D")
        .to_return(body: File.read("./spec/fixtures/events/o365/create.json"))

      WebMock.stub(:patch, "https://graph.microsoft.com/v1.0/users/dev%40acaprojects.onmicrosoft.com/calendar/events/")
        .to_return(body: File.read("./spec/fixtures/events/o365/update.json"))
      WebMock.stub(:get, "https://graph.microsoft.com/v1.0/users/dev%40acaprojects.com/calendars")
        .to_return(body: File.read("./spec/fixtures/calendars/o365/show.json"))

      # Stub getting the host event
      WebMock.stub(:get, "https://graph.microsoft.com/v1.0/users/dev%40acaprojects.onmicrosoft.com/calendar/calendarView?startDateTime=2020-08-26T14%3A00%3A00-00%3A00&endDateTime=2020-08-27T13%3A59%3A59-00%3A00&%24filter=iCalUId+eq+%27040000008200E00074C5B7101A82E008000000006DE2E3761F8AD6010000000000000000100000009CCCDBB1F09DE74D8B157797D97F6A10%27&%24top=10000")
        .to_return(body: File.read("./spec/fixtures/events/o365/events_query.json"))

      req_body = EventsHelper.create_event_input
      evt_resp = client.post(EVENTS_BASE, headers: headers, body: req_body)
      created_event = JSON.parse(evt_resp.body)
      created_event_id = created_event["id"].to_s

      WebMock.stub(:get, "https://graph.microsoft.com/v1.0/users/room1%40example.com/calendar/calendarView?startDateTime=2020-08-26T14:00:00-00:00&endDateTime=2020-08-27T13:59:59-00:00&%24filter=iCalUId+eq+%27040000008200E00074C5B7101A82E008000000006DE2E3761F8AD6010000000000000000100000009CCCDBB1F09DE74D8B157797D97F6A10%27&$top=10000")
        .to_return(EventsHelper.event_query_response(created_event_id))

      # Guest Update
      req_body = EventsHelper.update_event_input
      resp = client.patch("#{EVENTS_BASE}/#{created_event_id}?system_id=sys-rJQQlR4Cn7", headers: Mock::Headers.office365_guest(created_event_id, "sys-rJQQlR4Cn7"), body: req_body)
      body = resp.body
      updated_event = JSON.parse(body)

      # Should have only updated extension in metadata record
      evt_meta = EventMetadata.find_by(event_id: updated_event["id"].to_s)
      evt_meta.event_start.should eq(1598503500)                      # unchanged event start
      evt_meta.event_end.should eq(1598507160)                        # unchanged event end
      evt_meta.ext_data.should eq({"foo" => "bar", "fizz" => "buzz"}) # updated event extension
    end

    it "#for user calendar" do
      WebMock.stub(:get, "https://graph.microsoft.com/v1.0/users/dev%40acaprojects.com/calendar?")
        .to_return(body: File.read("./spec/fixtures/calendars/o365/show.json"))

      WebMock.stub(:get, "https://graph.microsoft.com/v1.0/users/dev%40acaprojects.com/calendars")
        .to_return(body: File.read("./spec/fixtures/calendars/o365/show.json"))
      WebMock.stub(:post, "https://graph.microsoft.com/v1.0/users/dev%40acaprojects.onmicrosoft.com/calendar/events")
        .to_return(body: File.read("./spec/fixtures/events/o365/create.json"))

      WebMock.stub(:get, "https://graph.microsoft.com/v1.0/users/room1%40example.com/calendar/events/AAMkADE3YmQxMGQ2LTRmZDgtNDljYy1hNDg1LWM0NzFmMGI0ZTQ3YgBGAAAAAADFYQb3DJ_xSJHh14kbXHWhBwB08dwEuoS_QYSBDzuv558sAAAAAAENAAB08dwEuoS_QYSBDzuv558sAACGVOwUAAA%3D")
        .to_return(body: File.read("./spec/fixtures/events/o365/create.json"))
      WebMock.stub(:patch, "https://graph.microsoft.com/v1.0/users/dev%40acaprojects.onmicrosoft.com/calendar/events/AAMkADE3YmQxMGQ2LTRmZDgtNDljYy1hNDg1LWM0NzFmMGI0ZTQ3YgBGAAAAAADFYQb3DJ_xSJHh14kbXHWhBwB08dwEuoS_QYSBDzuv558sAAAAAAENAAB08dwEuoS_QYSBDzuv558sAACGVOwUAAA%3D")
        .to_return(body: File.read("./spec/fixtures/events/o365/update.json"))

      WebMock.stub(:get, "https://graph.microsoft.com/v1.0/users/dev%40acaprojects.onmicrosoft.com/calendar/calendarView?startDateTime=2020-08-26T14%3A00%3A00-00%3A00&endDateTime=2020-08-27T13%3A59%3A59-00%3A00&%24filter=iCalUId+eq+%27040000008200E00074C5B7101A82E008000000006DE2E3761F8AD6010000000000000000100000009CCCDBB1F09DE74D8B157797D97F6A10%27&%24top=10000")
        .to_return(body: File.read("./spec/fixtures/events/o365/events_query.json"))

      req_body = EventsHelper.create_event_input

      created_event = JSON.parse(client.post(EVENTS_BASE, headers: headers, body: req_body).body)
      created_event_id = created_event["id"].to_s

      WebMock.stub(:get, "https://graph.microsoft.com/v1.0/users/room1%40example.com/calendar/calendarView?startDateTime=2020-08-26T14:00:00-00:00&endDateTime=2020-08-27T13:59:59-00:00&%24filter=iCalUId+eq+%27040000008200E00074C5B7101A82E008000000006DE2E3761F8AD6010000000000000000100000009CCCDBB1F09DE74D8B157797D97F6A10%27&$top=10000")
        .to_return(EventsHelper.event_query_response(created_event_id))

      # Update
      req_body = EventsHelper.update_event_input
      system_id = "sys-rJQQlR4Cn7"
      resp = client.patch("#{EVENTS_BASE}/#{created_event["id"]}?system_id=#{system_id}", headers: headers, body: req_body)

      updated_event = JSON.parse(resp.body)
      updated_event["event_start"].should eq(1598504460)
      updated_event["event_end"].should eq(1598508120)
    end
  end

  describe "permission", tags: ["auth", "group-event"] do
    it "#add_attendee should NOT allow adding public or same tenant users to PRIVATE events" do
      WebMock.stub(:post, "https://graph.microsoft.com/v1.0/users/dev%40acaprojects.onmicrosoft.com/calendar/events")
        .to_return(body: File.read("./spec/fixtures/events/o365/create.json"))

      WebMock.stub(:get, "https://graph.microsoft.com/v1.0/users/room1%40example.com/calendar/events/AAMkADE3YmQxMGQ2LTRmZDgtNDljYy1hNDg1LWM0NzFmMGI0ZTQ3YgBGAAAAAADFYQb3DJ_xSJHh14kbXHWhBwB08dwEuoS_QYSBDzuv558sAAAAAAENAAB08dwEuoS_QYSBDzuv558sAACGVOwUAAA%3D")
        .to_return(body: File.read("./spec/fixtures/events/o365/create.json"))

      WebMock.stub(:patch, "https://graph.microsoft.com/v1.0/users/dev%40acaprojects.onmicrosoft.com/calendar/events/AAMkADE3YmQxMGQ2LTRmZDgtNDljYy1hNDg1LWM0NzFmMGI0ZTQ3YgBGAAAAAADFYQb3DJ_xSJHh14kbXHWhBwB08dwEuoS_QYSBDzuv558sAAAAAAENAAB08dwEuoS_QYSBDzuv558sAACGVOwUAAA%3D")
        .to_return(body: File.read("./spec/fixtures/events/o365/update.json"))

      WebMock.stub(:get, "https://graph.microsoft.com/v1.0/users/dev%40acaprojects.com/calendars")
        .to_return(body: File.read("./spec/fixtures/calendars/o365/show.json"))

      # Stub getting the host event
      WebMock.stub(:get, "https://graph.microsoft.com/v1.0/users/dev%40acaprojects.onmicrosoft.com/calendar/calendarView?startDateTime=2020-08-26T14%3A00%3A00-00%3A00&endDateTime=2020-08-27T13%3A59%3A59-00%3A00&%24filter=iCalUId+eq+%27040000008200E00074C5B7101A82E008000000006DE2E3761F8AD6010000000000000000100000009CCCDBB1F09DE74D8B157797D97F6A10%27&%24top=10000")
        .to_return(body: File.read("./spec/fixtures/events/o365/events_query.json"))

      req_body = EventsHelper.create_event_input(permission: PlaceOS::Model::EventMetadata::Permission::PRIVATE)

      event = JSON.parse(client.post(EVENTS_BASE, headers: headers, body: req_body).body).as_h
      event_id = event["id"].to_s

      WebMock.stub(:get, "https://graph.microsoft.com/v1.0/users/room1%40example.com/calendar/calendarView?startDateTime=2020-08-26T14:00:00-00:00&endDateTime=2020-08-27T13:59:59-00:00&%24filter=iCalUId+eq+%27040000008200E00074C5B7101A82E008000000006DE2E3761F8AD6010000000000000000100000009CCCDBB1F09DE74D8B157797D97F6A10%27&$top=10000")
        .to_return(EventsHelper.event_query_response(event_id))

      system_id = "sys-rJQQlR4Cn7"

      # public user
      no_auth_headers = Mock::Headers.office365_no_auth
      response = client.post(%(#{EVENTS_BASE}/#{event_id}/attendee?system_id=#{system_id}), headers: no_auth_headers, body: {
        name:           "User Two",
        email:          "user-two@example.com",
        checked_in:     true,
        visit_expected: true,
      }.to_json)
      response.status_code.should eq(401)

      # same tenant user
      same_tenant_headers = Mock::Headers.office365_normal_user(email: "user-three@example.com")
      response = client.post(%(#{EVENTS_BASE}/#{event_id}/attendee?system_id=#{system_id}), headers: same_tenant_headers, body: {
        name:           "User Three",
        email:          "user-three@example.com",
        checked_in:     true,
        visit_expected: true,
      }.to_json)
      response.status_code.should eq(403)

      event_metadata = EventMetadata.find_by(event_id: event_id)
      # Should only have the event creator and room
      event_metadata.attendees.count.should eq(2)

      guests = event_metadata.attendees.map(&.guest.not_nil!)
      (guests.map(&.email) - ["jon@example.com", "dev@acaprojects.onmicrosoft.com"]).size.should eq(0)
    end

    it "#add_attendee should allow adding same tenant users to OPEN events" do
      WebMock.stub(:post, "https://graph.microsoft.com/v1.0/users/dev%40acaprojects.onmicrosoft.com/calendar/events")
        .to_return(body: File.read("./spec/fixtures/events/o365/create.json"))

      WebMock.stub(:get, "https://graph.microsoft.com/v1.0/users/room1%40example.com/calendar/events/AAMkADE3YmQxMGQ2LTRmZDgtNDljYy1hNDg1LWM0NzFmMGI0ZTQ3YgBGAAAAAADFYQb3DJ_xSJHh14kbXHWhBwB08dwEuoS_QYSBDzuv558sAAAAAAENAAB08dwEuoS_QYSBDzuv558sAACGVOwUAAA%3D")
        .to_return(body: File.read("./spec/fixtures/events/o365/create.json"))

      WebMock.stub(:patch, "https://graph.microsoft.com/v1.0/users/dev%40acaprojects.onmicrosoft.com/calendar/events/AAMkADE3YmQxMGQ2LTRmZDgtNDljYy1hNDg1LWM0NzFmMGI0ZTQ3YgBGAAAAAADFYQb3DJ_xSJHh14kbXHWhBwB08dwEuoS_QYSBDzuv558sAAAAAAENAAB08dwEuoS_QYSBDzuv558sAACGVOwUAAA%3D")
        .to_return(body: File.read("./spec/fixtures/events/o365/update.json"))

      WebMock.stub(:get, "https://graph.microsoft.com/v1.0/users/dev%40acaprojects.com/calendars")
        .to_return(body: File.read("./spec/fixtures/calendars/o365/show.json"))

      # Stub getting the host event
      WebMock.stub(:get, "https://graph.microsoft.com/v1.0/users/dev%40acaprojects.onmicrosoft.com/calendar/calendarView?startDateTime=2020-08-26T14%3A00%3A00-00%3A00&endDateTime=2020-08-27T13%3A59%3A59-00%3A00&%24filter=iCalUId+eq+%27040000008200E00074C5B7101A82E008000000006DE2E3761F8AD6010000000000000000100000009CCCDBB1F09DE74D8B157797D97F6A10%27&%24top=10000")
        .to_return(body: File.read("./spec/fixtures/events/o365/events_query.json"))

      req_body = EventsHelper.create_event_input(permission: PlaceOS::Model::EventMetadata::Permission::OPEN)

      event = JSON.parse(client.post(EVENTS_BASE, headers: headers, body: req_body).body).as_h
      event_id = event["id"].to_s

      WebMock.stub(:get, "https://graph.microsoft.com/v1.0/users/room1%40example.com/calendar/calendarView?startDateTime=2020-08-26T14:00:00-00:00&endDateTime=2020-08-27T13:59:59-00:00&%24filter=iCalUId+eq+%27040000008200E00074C5B7101A82E008000000006DE2E3761F8AD6010000000000000000100000009CCCDBB1F09DE74D8B157797D97F6A10%27&$top=10000")
        .to_return(EventsHelper.event_query_response(event_id))

      system_id = "sys-rJQQlR4Cn7"

      # public user
      no_auth_headers = Mock::Headers.office365_no_auth
      response = client.post(%(#{EVENTS_BASE}/#{event_id}/attendee?system_id=#{system_id}), headers: no_auth_headers, body: {
        name:           "User Two",
        email:          "user-two@example.com",
        checked_in:     true,
        visit_expected: true,
      }.to_json)
      response.status_code.should eq(401)

      # same tenant user
      same_tenant_headers = Mock::Headers.office365_normal_user(email: "user-three@example.com")
      response = client.post(%(#{EVENTS_BASE}/#{event_id}/attendee?system_id=#{system_id}), headers: same_tenant_headers, body: {
        name:           "User Three",
        email:          "user-three@example.com",
        checked_in:     true,
        visit_expected: true,
      }.to_json)
      response.status_code.should eq(200)

      event_metadata = EventMetadata.find_by(event_id: event_id)
      event_metadata.attendees.count.should eq(3)

      guests = event_metadata.attendees.map(&.guest.not_nil!)
      (guests.map(&.email) - [
        "jon@example.com",
        "dev@acaprojects.onmicrosoft.com",
        "user-three@example.com",
      ]).size.should eq(0)
    end

    it "#add_attendee should allow adding anyone to PUBLIC events" do
      WebMock.stub(:post, "https://graph.microsoft.com/v1.0/users/dev%40acaprojects.onmicrosoft.com/calendar/events")
        .to_return(body: File.read("./spec/fixtures/events/o365/create.json"))

      WebMock.stub(:get, "https://graph.microsoft.com/v1.0/users/room1%40example.com/calendar/events/AAMkADE3YmQxMGQ2LTRmZDgtNDljYy1hNDg1LWM0NzFmMGI0ZTQ3YgBGAAAAAADFYQb3DJ_xSJHh14kbXHWhBwB08dwEuoS_QYSBDzuv558sAAAAAAENAAB08dwEuoS_QYSBDzuv558sAACGVOwUAAA%3D")
        .to_return(body: File.read("./spec/fixtures/events/o365/create.json"))

      WebMock.stub(:patch, "https://graph.microsoft.com/v1.0/users/dev%40acaprojects.onmicrosoft.com/calendar/events/AAMkADE3YmQxMGQ2LTRmZDgtNDljYy1hNDg1LWM0NzFmMGI0ZTQ3YgBGAAAAAADFYQb3DJ_xSJHh14kbXHWhBwB08dwEuoS_QYSBDzuv558sAAAAAAENAAB08dwEuoS_QYSBDzuv558sAACGVOwUAAA%3D")
        .to_return(body: File.read("./spec/fixtures/events/o365/update.json"))

      WebMock.stub(:get, "https://graph.microsoft.com/v1.0/users/dev%40acaprojects.com/calendars")
        .to_return(body: File.read("./spec/fixtures/calendars/o365/show.json"))

      # Stub getting the host event
      WebMock.stub(:get, "https://graph.microsoft.com/v1.0/users/dev%40acaprojects.onmicrosoft.com/calendar/calendarView?startDateTime=2020-08-26T14%3A00%3A00-00%3A00&endDateTime=2020-08-27T13%3A59%3A59-00%3A00&%24filter=iCalUId+eq+%27040000008200E00074C5B7101A82E008000000006DE2E3761F8AD6010000000000000000100000009CCCDBB1F09DE74D8B157797D97F6A10%27&%24top=10000")
        .to_return(body: File.read("./spec/fixtures/events/o365/events_query.json"))

      req_body = EventsHelper.create_event_input(permission: PlaceOS::Model::EventMetadata::Permission::PUBLIC)

      event = JSON.parse(client.post(EVENTS_BASE, headers: headers, body: req_body).body).as_h
      event_id = event["id"].to_s

      WebMock.stub(:get, "https://graph.microsoft.com/v1.0/users/room1%40example.com/calendar/calendarView?startDateTime=2020-08-26T14:00:00-00:00&endDateTime=2020-08-27T13:59:59-00:00&%24filter=iCalUId+eq+%27040000008200E00074C5B7101A82E008000000006DE2E3761F8AD6010000000000000000100000009CCCDBB1F09DE74D8B157797D97F6A10%27&$top=10000")
        .to_return(EventsHelper.event_query_response(event_id))

      system_id = "sys-rJQQlR4Cn7"

      # public user
      no_auth_headers = Mock::Headers.office365_no_auth
      response = client.post(%(#{EVENTS_BASE}/#{event_id}/attendee?system_id=#{system_id}), headers: no_auth_headers, body: {
        name:           "User Two",
        email:          "user-two@example.com",
        checked_in:     true,
        visit_expected: true,
      }.to_json)
      response.status_code.should eq(200)

      # same tenant user
      same_tenant_headers = Mock::Headers.office365_normal_user(email: "user-three@example.com")
      response = client.post(%(#{EVENTS_BASE}/#{event_id}/attendee?system_id=#{system_id}), headers: same_tenant_headers, body: {
        name:           "User Three",
        email:          "user-three@example.com",
        checked_in:     true,
        visit_expected: true,
      }.to_json)
      response.status_code.should eq(200)

      event_metadata = EventMetadata.find_by(event_id: event_id)
      event_metadata.attendees.count.should eq(4)

      guests = event_metadata.attendees.map(&.guest.not_nil!)
      (guests.map(&.email) - [
        "jon@example.com",
        "dev@acaprojects.onmicrosoft.com",
        "user-two@example.com",
        "user-three@example.com",
      ]).size.should eq(0)
    end

    it "#add_attendee only emails new attendees by default and notifies everyone when notify_existing_attendees=true" do
      WebMock.stub(:post, "https://graph.microsoft.com/v1.0/users/dev%40acaprojects.onmicrosoft.com/calendar/events")
        .to_return(body: File.read("./spec/fixtures/events/o365/create.json"))

      WebMock.stub(:get, "https://graph.microsoft.com/v1.0/users/room1%40example.com/calendar/events/AAMkADE3YmQxMGQ2LTRmZDgtNDljYy1hNDg1LWM0NzFmMGI0ZTQ3YgBGAAAAAADFYQb3DJ_xSJHh14kbXHWhBwB08dwEuoS_QYSBDzuv558sAAAAAAENAAB08dwEuoS_QYSBDzuv558sAACGVOwUAAA%3D")
        .to_return(body: File.read("./spec/fixtures/events/o365/create.json"))

      captured_patch_bodies = [] of String
      WebMock.stub(:patch, "https://graph.microsoft.com/v1.0/users/dev%40acaprojects.onmicrosoft.com/calendar/events/AAMkADE3YmQxMGQ2LTRmZDgtNDljYy1hNDg1LWM0NzFmMGI0ZTQ3YgBGAAAAAADFYQb3DJ_xSJHh14kbXHWhBwB08dwEuoS_QYSBDzuv558sAAAAAAENAAB08dwEuoS_QYSBDzuv558sAACGVOwUAAA%3D")
        .to_return do |request|
          captured_patch_bodies << (request.body.try(&.gets_to_end) || "")
          HTTP::Client::Response.new(200, body: File.read("./spec/fixtures/events/o365/update.json"))
        end

      WebMock.stub(:get, "https://graph.microsoft.com/v1.0/users/dev%40acaprojects.com/calendars")
        .to_return(body: File.read("./spec/fixtures/calendars/o365/show.json"))

      # Stub getting the host event
      WebMock.stub(:get, "https://graph.microsoft.com/v1.0/users/dev%40acaprojects.onmicrosoft.com/calendar/calendarView?startDateTime=2020-08-26T14%3A00%3A00-00%3A00&endDateTime=2020-08-27T13%3A59%3A59-00%3A00&%24filter=iCalUId+eq+%27040000008200E00074C5B7101A82E008000000006DE2E3761F8AD6010000000000000000100000009CCCDBB1F09DE74D8B157797D97F6A10%27&%24top=10000")
        .to_return(body: File.read("./spec/fixtures/events/o365/events_query.json"))

      req_body = EventsHelper.create_event_input(permission: PlaceOS::Model::EventMetadata::Permission::PUBLIC)

      event = JSON.parse(client.post(EVENTS_BASE, headers: headers, body: req_body).body).as_h
      event_id = event["id"].to_s

      WebMock.stub(:get, "https://graph.microsoft.com/v1.0/users/room1%40example.com/calendar/calendarView?startDateTime=2020-08-26T14:00:00-00:00&endDateTime=2020-08-27T13:59:59-00:00&%24filter=iCalUId+eq+%27040000008200E00074C5B7101A82E008000000006DE2E3761F8AD6010000000000000000100000009CCCDBB1F09DE74D8B157797D97F6A10%27&$top=10000")
        .to_return(EventsHelper.event_query_response(event_id))

      system_id = "sys-rJQQlR4Cn7"

      # Default: existing attendees are not notified, so only the attendees
      # property is sent upstream.
      response = client.post(%(#{EVENTS_BASE}/#{event_id}/attendee?system_id=#{system_id}), headers: Mock::Headers.office365_no_auth, body: {
        name:           "User Two",
        email:          "user-two@example.com",
        checked_in:     true,
        visit_expected: true,
      }.to_json)
      response.status_code.should eq(200)

      captured_patch_bodies.size.should eq(1)
      JSON.parse(captured_patch_bodies[0]).as_h.keys.should eq(["attendees"])

      # Opt-in: notify existing attendees -> full event body sent upstream.
      response = client.post(%(#{EVENTS_BASE}/#{event_id}/attendee?system_id=#{system_id}&notify_existing_attendees=true), headers: Mock::Headers.office365_no_auth, body: {
        name:           "User Three",
        email:          "user-three@example.com",
        checked_in:     true,
        visit_expected: true,
      }.to_json)
      response.status_code.should eq(200)

      captured_patch_bodies.size.should eq(2)
      full_body = JSON.parse(captured_patch_bodies[1]).as_h
      full_body.has_key?("attendees").should be_true
      full_body.keys.size.should be > 1
    end

    it "#delete_attendee should ONLY allow removing self from PRIVATE events" do
      WebMock.stub(:post, "https://graph.microsoft.com/v1.0/users/dev%40acaprojects.onmicrosoft.com/calendar/events")
        .to_return(body: File.read("./spec/fixtures/events/o365/create.json"))

      WebMock.stub(:get, "https://graph.microsoft.com/v1.0/users/room1%40example.com/calendar/events/AAMkADE3YmQxMGQ2LTRmZDgtNDljYy1hNDg1LWM0NzFmMGI0ZTQ3YgBGAAAAAADFYQb3DJ_xSJHh14kbXHWhBwB08dwEuoS_QYSBDzuv558sAAAAAAENAAB08dwEuoS_QYSBDzuv558sAACGVOwUAAA%3D")
        .to_return(body: File.read("./spec/fixtures/events/o365/create.json"))

      WebMock.stub(:patch, "https://graph.microsoft.com/v1.0/users/dev%40acaprojects.onmicrosoft.com/calendar/events/AAMkADE3YmQxMGQ2LTRmZDgtNDljYy1hNDg1LWM0NzFmMGI0ZTQ3YgBGAAAAAADFYQb3DJ_xSJHh14kbXHWhBwB08dwEuoS_QYSBDzuv558sAAAAAAENAAB08dwEuoS_QYSBDzuv558sAACGVOwUAAA%3D")
        .to_return(body: File.read("./spec/fixtures/events/o365/update.json"))

      WebMock.stub(:get, "https://graph.microsoft.com/v1.0/users/dev%40acaprojects.com/calendars")
        .to_return(body: File.read("./spec/fixtures/calendars/o365/show.json"))

      # Stub getting the host event
      WebMock.stub(:get, "https://graph.microsoft.com/v1.0/users/dev%40acaprojects.onmicrosoft.com/calendar/calendarView?startDateTime=2020-08-26T14%3A00%3A00-00%3A00&endDateTime=2020-08-27T13%3A59%3A59-00%3A00&%24filter=iCalUId+eq+%27040000008200E00074C5B7101A82E008000000006DE2E3761F8AD6010000000000000000100000009CCCDBB1F09DE74D8B157797D97F6A10%27&%24top=10000")
        .to_return(body: File.read("./spec/fixtures/events/o365/events_query.json"))

      req_body = EventsHelper.create_event_input(permission: PlaceOS::Model::EventMetadata::Permission::PRIVATE)

      event = JSON.parse(client.post(EVENTS_BASE, headers: headers, body: req_body).body).as_h
      event_id = event["id"].to_s

      WebMock.stub(:get, "https://graph.microsoft.com/v1.0/users/room1%40example.com/calendar/calendarView?startDateTime=2020-08-26T14:00:00-00:00&endDateTime=2020-08-27T13:59:59-00:00&%24filter=iCalUId+eq+%27040000008200E00074C5B7101A82E008000000006DE2E3761F8AD6010000000000000000100000009CCCDBB1F09DE74D8B157797D97F6A10%27&$top=10000")
        .to_return(EventsHelper.event_query_response(event_id))

      system_id = "sys-rJQQlR4Cn7"

      # public user should NOT be able to delete attendees
      no_auth_headers = Mock::Headers.office365_no_auth
      response = client.delete(%(#{EVENTS_BASE}/#{event_id}/attendee/jon@example.com?system_id=#{system_id}), headers: no_auth_headers)
      response.status_code.should eq(401)

      # same tenant user should NOT be able to delete other attendees
      same_tenant_headers = Mock::Headers.office365_normal_user(email: "user-three@example.com")
      response = client.delete(%(#{EVENTS_BASE}/#{event_id}/attendee/jon@example.com?system_id=#{system_id}), headers: same_tenant_headers)
      response.status_code.should eq(403)

      # same tenant user deleting themselves
      same_tenant_headers = Mock::Headers.office365_normal_user(email: "jon@example.com")
      response = client.delete(%(#{EVENTS_BASE}/#{event_id}/attendee/jon@example.com?system_id=#{system_id}), headers: same_tenant_headers)
      response.status_code.should eq(200)

      event_metadata = EventMetadata.find_by(event_id: event_id)
      # Should only have the room
      event_metadata.attendees.count.should eq(1)

      guests = event_metadata.attendees.map(&.guest.not_nil!)
      (guests.map(&.email) - ["dev@acaprojects.onmicrosoft.com"]).size.should eq(0)
    end

    it "#delete_attendee should ONLY allow removing self from OPEN events" do
      WebMock.stub(:post, "https://graph.microsoft.com/v1.0/users/dev%40acaprojects.onmicrosoft.com/calendar/events")
        .to_return(body: File.read("./spec/fixtures/events/o365/create.json"))

      WebMock.stub(:get, "https://graph.microsoft.com/v1.0/users/room1%40example.com/calendar/events/AAMkADE3YmQxMGQ2LTRmZDgtNDljYy1hNDg1LWM0NzFmMGI0ZTQ3YgBGAAAAAADFYQb3DJ_xSJHh14kbXHWhBwB08dwEuoS_QYSBDzuv558sAAAAAAENAAB08dwEuoS_QYSBDzuv558sAACGVOwUAAA%3D")
        .to_return(body: File.read("./spec/fixtures/events/o365/create.json"))

      WebMock.stub(:patch, "https://graph.microsoft.com/v1.0/users/dev%40acaprojects.onmicrosoft.com/calendar/events/AAMkADE3YmQxMGQ2LTRmZDgtNDljYy1hNDg1LWM0NzFmMGI0ZTQ3YgBGAAAAAADFYQb3DJ_xSJHh14kbXHWhBwB08dwEuoS_QYSBDzuv558sAAAAAAENAAB08dwEuoS_QYSBDzuv558sAACGVOwUAAA%3D")
        .to_return(body: File.read("./spec/fixtures/events/o365/update.json"))

      WebMock.stub(:get, "https://graph.microsoft.com/v1.0/users/dev%40acaprojects.com/calendars")
        .to_return(body: File.read("./spec/fixtures/calendars/o365/show.json"))

      # Stub getting the host event
      WebMock.stub(:get, "https://graph.microsoft.com/v1.0/users/dev%40acaprojects.onmicrosoft.com/calendar/calendarView?startDateTime=2020-08-26T14%3A00%3A00-00%3A00&endDateTime=2020-08-27T13%3A59%3A59-00%3A00&%24filter=iCalUId+eq+%27040000008200E00074C5B7101A82E008000000006DE2E3761F8AD6010000000000000000100000009CCCDBB1F09DE74D8B157797D97F6A10%27&%24top=10000")
        .to_return(body: File.read("./spec/fixtures/events/o365/events_query.json"))

      req_body = EventsHelper.create_event_input(permission: PlaceOS::Model::EventMetadata::Permission::OPEN)

      event = JSON.parse(client.post(EVENTS_BASE, headers: headers, body: req_body).body).as_h
      event_id = event["id"].to_s

      WebMock.stub(:get, "https://graph.microsoft.com/v1.0/users/room1%40example.com/calendar/calendarView?startDateTime=2020-08-26T14:00:00-00:00&endDateTime=2020-08-27T13:59:59-00:00&%24filter=iCalUId+eq+%27040000008200E00074C5B7101A82E008000000006DE2E3761F8AD6010000000000000000100000009CCCDBB1F09DE74D8B157797D97F6A10%27&$top=10000")
        .to_return(EventsHelper.event_query_response(event_id))

      system_id = "sys-rJQQlR4Cn7"

      # public user should NOT be able to delete attendees
      no_auth_headers = Mock::Headers.office365_no_auth
      response = client.delete(%(#{EVENTS_BASE}/#{event_id}/attendee/jon@example.com?system_id=#{system_id}), headers: no_auth_headers)
      response.status_code.should eq(401)

      # same tenant user should NOT be able to delete other attendees
      same_tenant_headers = Mock::Headers.office365_normal_user(email: "user-three@example.com")
      response = client.delete(%(#{EVENTS_BASE}/#{event_id}/attendee/jon@example.com?system_id=#{system_id}), headers: same_tenant_headers)
      response.status_code.should eq(403)

      # same tenant user deleting themselves
      same_tenant_headers = Mock::Headers.office365_normal_user(email: "jon@example.com")
      response = client.delete(%(#{EVENTS_BASE}/#{event_id}/attendee/jon@example.com?system_id=#{system_id}), headers: same_tenant_headers)
      response.status_code.should eq(200)

      event_metadata = EventMetadata.find_by(event_id: event_id)
      # Should only have the room
      event_metadata.attendees.count.should eq(1)

      guests = event_metadata.attendees.map(&.guest.not_nil!)
      (guests.map(&.email) - ["dev@acaprojects.onmicrosoft.com"]).size.should eq(0)
    end

    pending "#index should return a list of PUBLIC events for unauthenticated users" do
      WebMock.stub(:get, "https://graph.microsoft.com/v1.0/users/dev%40acaprojects.com/calendar?")
        .to_return(body: File.read("./spec/fixtures/calendars/o365/show.json"))
      SystemsHelper.load_fixture("systems.json", zones: ["z1"])
      WebMock.stub(:post, "https://graph.microsoft.com/v1.0/%24batch")
        .to_return(body: File.read("./spec/fixtures/events/o365/batch_index.json"))

      tenant = get_tenant

      # private booking
      private_event = EventMetadatasHelper.create_event(
        tenant.id,
        event_start: 10.minutes.from_now.to_unix,
        event_end: 50.minutes.from_now.to_unix,
        permission: PlaceOS::Model::EventMetadata::Permission::PRIVATE,
      )

      # open booking
      open_event = EventMetadatasHelper.create_event(
        tenant.id,
        event_start: 10.minutes.from_now.to_unix,
        event_end: 50.minutes.from_now.to_unix,
        permission: PlaceOS::Model::EventMetadata::Permission::OPEN,
      )

      # public booking
      public_event = EventMetadatasHelper.create_event(
        tenant.id,
        event_start: 10.minutes.from_now.to_unix,
        event_end: 50.minutes.from_now.to_unix,
        permission: PlaceOS::Model::EventMetadata::Permission::PUBLIC,
      )

      starting = 5.minutes.from_now.to_unix
      ending = 90.minutes.from_now.to_unix

      # public user
      no_auth_headers = Mock::Headers.office365_no_auth
      response = client.get("#{EVENTS_BASE}?zone_ids=z1&period_start=#{starting}&period_end=#{starting}", headers: no_auth_headers)
      response.status_code.should eq(200)
      events = JSON.parse(response.body).as_a
      events.size.should eq(1)
      events.map(&.["id"]).should_not contain(private_event.id)
      events.map(&.["id"]).should_not contain(open_event.id)
      events.map(&.["id"]).should contain(public_event.id)
    end

    pending "#index should return a list of OPEN and PUBLIC events for same tenant users" do
      WebMock.stub(:get, "https://graph.microsoft.com/v1.0/users/dev%40acaprojects.com/calendar?")
        .to_return(body: File.read("./spec/fixtures/calendars/o365/show.json"))
      SystemsHelper.load_fixture("systems.json", zones: ["z1"])
      WebMock.stub(:post, "https://graph.microsoft.com/v1.0/%24batch")
        .to_return(body: File.read("./spec/fixtures/events/o365/batch_index.json"))

      tenant = get_tenant

      # private booking
      private_event = EventMetadatasHelper.create_event(
        tenant.id,
        event_start: 10.minutes.from_now.to_unix,
        event_end: 50.minutes.from_now.to_unix,
        permission: PlaceOS::Model::EventMetadata::Permission::PRIVATE,
      )

      # open booking
      open_event = EventMetadatasHelper.create_event(
        tenant.id,
        event_start: 10.minutes.from_now.to_unix,
        event_end: 50.minutes.from_now.to_unix,
        permission: PlaceOS::Model::EventMetadata::Permission::OPEN,
      )

      # public booking
      public_event = EventMetadatasHelper.create_event(
        tenant.id,
        event_start: 10.minutes.from_now.to_unix,
        event_end: 50.minutes.from_now.to_unix,
        permission: PlaceOS::Model::EventMetadata::Permission::PUBLIC,
      )

      starting = 5.minutes.from_now.to_unix
      ending = 90.minutes.from_now.to_unix

      # same tenant user
      same_tenant_headers = Mock::Headers.office365_normal_user(email: "user-four@example.com")
      response = client.get("#{EVENTS_BASE}?zone_ids=z1&period_start=#{starting}&period_end=#{starting}", headers: same_tenant_headers)
      response.status_code.should eq(200)
      events = JSON.parse(response.body).as_a
      events.size.should eq(1)
      events.map(&.["id"]).should_not contain(private_event.id)
      events.map(&.["id"]).should contain(open_event.id)
      events.map(&.["id"]).should contain(public_event.id)
    end

    pending "#index should return a list of PRIVATE, OPEN, and PUBLIC group-event events for the event creator" do
    end

    pending "#index should NOT include attendee details for unauthenticated users" do
    end

    pending "#destroy_attendee should allow same tenant users to remove attendees from OPEN events" do
    end
  end

  describe "#show" do
    before_each do
      EventsHelper.stub_show_endpoints
    end

    it "details for event with limited guest access" do
      WebMock.stub(:get, /^https:\/\/graph\.microsoft\.com\/v1\.0\/users\/[^\/]*\/calendar\/events\/.*/)
        .to_return(body: File.read("./spec/fixtures/events/o365/create.json"))

      # Create event
      req_body = EventsHelper.create_event_input

      created_event = JSON.parse(client.post(EVENTS_BASE, headers: Mock::Headers.office365_guest, body: req_body).body)
      created_event_id = created_event["id"].to_s

      WebMock.stub(:get, /^https:\/\/graph\.microsoft\.com\/v1\.0\/users\/[^\/]*\/calendar\/calendarView\?.*/)
        .to_return(EventsHelper.event_query_response(created_event_id))

      # Fetch guest event details
      response = client.get("#{EVENTS_BASE}/#{created_event["id"]}", headers: Mock::Headers.office365_guest(created_event_id, "sys-rJQQlR4Cn7"))
      response.status_code.should eq(200)
      event = JSON.parse(response.body)

      event["event_start"].should eq(1598503500)
      event["event_end"].should eq(1598507160)
    end

    it "details for event with guest access and event is recurring instance" do
      WebMock.stub(:get, "https://graph.microsoft.com/v1.0/users/dev%40acaprojects.com/calendar?")
        .to_return(body: File.read("./spec/fixtures/events/o365/show_recurring.json"))
      WebMock.stub(:post, "https://graph.microsoft.com/v1.0/users/dev%40acaprojects.onmicrosoft.com/calendar/events")
        .to_return(body: File.read("./spec/fixtures/events/o365/show_recurring.json"))

      WebMock.stub(:get, "https://graph.microsoft.com/v1.0/users/dev%40acaprojects.com/calendars")
        .to_return(body: File.read("./spec/fixtures/events/o365/show_recurring.json"))

      WebMock.stub(:get, "https://graph.microsoft.com/v1.0/users/room1%40example.com/calendar/events/event_instance_of_recurrence_id")
        .to_return(body: File.read("./spec/fixtures/events/o365/show_recurring.json"))

      WebMock.stub(:get, "https://graph.microsoft.com/v1.0/users/room1%40example.com/calendar/events/AAMkADE3YmQxMGQ2LTRmZDgtNDljYy1hNDg1LWM0NzFmMGI0ZTQ3YgBGAAAAAADFYQb3DJ_xSJHh14kbXHWhBwB08dwEuoS_QYSBDzuv558sAAAAAAENAAB08dwEuoS_QYSBDzuv558sAACGVOwUAAA=")
        .to_return(body: File.read("./spec/fixtures/events/o365/show_recurring.json"))

      # Create event which will create metadata with id that we'll use as seriesMasterId

      req_body = EventsHelper.create_recurring_event_input
      created_event = JSON.parse(client.post(EVENTS_BASE, headers: headers, body: req_body.to_s).body)
      created_event_id = created_event["id"].to_s
      created_ical_uid = created_event["ical_uid"].to_s

      WebMock.stub(:get, /^https:\/\/graph\.microsoft\.com\/v1\.0\/users\/[^\/]*\/calendar\/calendarView\?.*/)
        .to_return(EventsHelper.event_query_response(created_event_id, created_ical_uid))

      # Fetch guest event details that is an instance of master event created above
      event_instance_id = "event_instance_of_recurrence_id"
      response = client.get("#{EVENTS_BASE}/#{event_instance_id}?system_id=sys-rJQQlR4Cn7", headers: Mock::Headers.office365_guest(created_event_id, "sys-rJQQlR4Cn7"))
      response.status_code.should eq(200)

      event = JSON.parse(response.body)
      master_event_id = created_event["id"].to_s

      # Metadata should not exist for this event
      EventMetadata.find_by?(event_id: event_instance_id).should be_nil
      event["event_start"].should eq(1598503500)
      event["event_end"].should eq(1598507160)
      # Should have extension data stored on master event
      evt_meta = EventMetadata.find_by(event_id: created_event_id)
      evt_meta.recurring_master_id.should eq(master_event_id)
      event["extension_data"].should eq({"foo" => "bar"})
    end

    it "details for event with normal access" do
      WebMock.stub(:get, /^https:\/\/graph\.microsoft\.com\/v1\.0\/users\/[^\/]*\/calendar\/events\/?.*/)
        .to_return(body: File.read("./spec/fixtures/events/o365/create.json"))

      # Create event

      req_body = EventsHelper.create_event_input
      created_event = JSON.parse(client.post(EVENTS_BASE, headers: headers, body: req_body).body)
      created_event_id = created_event["id"].to_s

      WebMock.stub(:get, /^https:\/\/graph\.microsoft\.com\/v1\.0\/users\/[^\/]*\/calendar\/calendarView\?.*/)
        .to_return(EventsHelper.event_query_response(created_event_id))

      # Show for calendar
      response = client.get("#{EVENTS_BASE}/#{created_event_id}?calendar=dev@acaprojects.onmicrosoft.com", headers: headers)
      response.status_code.should eq(200)
      event = JSON.parse(response.body)

      event["event_start"].should eq(1598503500)
      event["event_end"].should eq(1598507160)

      # Show for room
      response = client.get("#{EVENTS_BASE}/#{created_event_id}?system_id=sys-rJQQlR4Cn7", headers: headers)
      response.status_code.should eq(200)
      event = JSON.parse(response.body)
      event["event_start"].should eq(1598503500)
      event["event_end"].should eq(1598507160)
    end

    it "details for event that is an recurring event instance with normal access" do
      WebMock.stub(:post, "https://graph.microsoft.com/v1.0/users/dev%40acaprojects.onmicrosoft.com/calendar/events")
        .to_return(body: File.read("./spec/fixtures/events/o365/create.json"))

      WebMock.stub(:get, "https://graph.microsoft.com/v1.0/users/room1%40example.com/calendar/events/event_instance_of_recurrence_id")
        .to_return(body: File.read("./spec/fixtures/events/o365/show_recurring.json"))

      WebMock.stub(:get, "https://graph.microsoft.com/v1.0/users/dev%40acaprojects.onmicrosoft.com/calendar/events/event_instance_of_recurrence_id")
        .to_return(body: File.read("./spec/fixtures/events/o365/show_recurring.json"))

      # Create event which will create metadata with id that we'll use as seriesMasterId

      req_body = EventsHelper.create_event_input
      created_event = JSON.parse(client.post(EVENTS_BASE, headers: headers, body: req_body).body)

      event_instance_id = "event_instance_of_recurrence_id"
      # Metadata should not exist for this event
      EventMetadata.find_by?(event_id: event_instance_id).should be_nil

      master_event_id = "AAMkADE3YmQxMGQ2LTRmZDgtNDljYy1hNDg1LWM0NzFmMGI0ZTQ3YgBGAAAAAADFYQb3DJ_xSJHh14kbXHWhBwB08dwEuoS_QYSBDzuv558sAAAAAAENAAB08dwEuoS_QYSBDzuv558sAACGVOwUAAA="
      ical_uid = "040000008200E00074C5B7101A82E008000000006DE2E3761F8AD6010000000000000000100000009CCCDBB1F09DE74D8B157797D97F6A10"

      created_event_id = created_event["id"].to_s

      WebMock.stub(:get, "https://graph.microsoft.com/v1.0/users/dev@acaprojects.onmicrosoft.com/calendar/calendarView?startDateTime=2020-08-30T14:00:00-00:00&endDateTime=2020-08-31T13:59:59-00:00&%24filter=iCalUId+eq+%27040000008200E00074C5B7101A82E008000000008CD0441F4E7FD60100000000000000001000000087A54520ECE5BD4AA552D826F3718E7F%27&$top=10000")
        .to_return(EventsHelper.event_query_response(created_event_id, ical_uid))

      WebMock.stub(:get, /^https:\/\/graph\.microsoft\.com\/v1\.0\/users\/[^\/]*\/calendar\/calendarView\?.*/)
        .to_return(EventsHelper.event_query_response(created_event_id, ical_uid))

      # Show event details for calendar params that is an instance of master event created above
      response = client.get("#{EVENTS_BASE}/#{event_instance_id}?calendar=dev@acaprojects.onmicrosoft.com", headers: headers)
      response.status_code.should eq(200)
      event = JSON.parse(response.body)
      event["event_start"].should eq(1598503500)
      event["event_end"].should eq(1598507160)

      evt_meta = EventMetadata.find_by(event_id: created_event_id)
      evt_meta.recurring_master_id.should eq(master_event_id)
      event["extension_data"]?.should eq({"foo" => "bar"})

      # Show event details for room/system params that is an instance of master event created above
      response = client.get("#{EVENTS_BASE}/#{event_instance_id}?system_id=sys-rJQQlR4Cn7", headers: headers)
      response.status_code.should eq(200)
      event_h = JSON.parse(response.body)

      event_h["event_start"].should eq(1598503500)
      event_h["event_end"].should eq(1598507160)

      # Should have extension data stored on master event
      event_h["extension_data"]?.should eq({"foo" => "bar"})
    end
  end

  it "#destroy the event for system" do
    WebMock.stub(:get, "https://graph.microsoft.com/v1.0/users/dev%40acaprojects.com/calendars")
      .to_return(body: File.read("./spec/fixtures/calendars/o365/show.json"))
    WebMock.stub(:post, "https://graph.microsoft.com/v1.0/users/dev%40acaprojects.onmicrosoft.com/calendar/events")
      .to_return(body: File.read("./spec/fixtures/events/o365/create.json"))

    WebMock.stub(:get, "https://graph.microsoft.com/v1.0/users/room1%40example.com/calendar/events/AAMkADE3YmQxMGQ2LTRmZDgtNDljYy1hNDg1LWM0NzFmMGI0ZTQ3YgBGAAAAAADFYQb3DJ_xSJHh14kbXHWhBwB08dwEuoS_QYSBDzuv558sAAAAAAENAAB08dwEuoS_QYSBDzuv558sAACGVOwUAAA=")
      .to_return(body: File.read("./spec/fixtures/events/o365/create.json"))

    WebMock.stub(:delete, /^https:\/\/graph\.microsoft\.com\/v1\.0\/users\/[^\/]*\/calendar\/events\/?.*/)
      .to_return(body: "")

    WebMock.stub(:get, /^https:\/\/graph\.microsoft\.com\/v1\.0\/users\/[^\/]*\/calendar\/events\/?.*/)
      .to_return(body: File.read("./spec/fixtures/events/o365/create.json"))

    # Create event
    req_body = EventsHelper.create_event_input
    created_event = JSON.parse(client.post(EVENTS_BASE, headers: headers, body: req_body).body)
    created_event_id = created_event["id"].as_s
    system_id = created_event["system"]["id"].as_s

    WebMock.stub(:get, /^https:\/\/graph\.microsoft\.com\/v1\.0\/users\/[^\/]*\/calendar\/calendarView\?.*/)
      .to_return(EventsHelper.event_query_response(created_event_id))

    # Should have created event meta
    metadata = EventMetadata.find_by?(event_id: created_event_id.to_s, system_id: system_id)
    metadata.should_not eq(nil)

    meta = metadata.not_nil!

    # delete
    resp = client.delete("#{EVENTS_BASE}/#{created_event_id}?system_id=#{meta.try &.system_id}", headers: headers)
    resp.success?.should be_true

    # Should have deleted event meta (no longer does this)
    # EventMetadata.find_by?(event_id: created_event_id.to_s, system_id: system_id).should eq(nil)
  end

  it "#approve marks room as accepted" do
    EventsHelper.stub_create_endpoints

    WebMock.stub(:get, "https://graph.microsoft.com/v1.0/users/room1%40example.com/calendar/events/AAMkADE3YmQxMGQ2LTRmZDgtNDljYy1hNDg1LWM0NzFmMGI0ZTQ3YgBGAAAAAADFYQb3DJ_xSJHh14kbXHWhBwB08dwEuoS_QYSBDzuv558sAAAAAAENAAB08dwEuoS_QYSBDzuv558sAACGVOwUAAA%3D")
      .to_return(body: File.read("./spec/fixtures/events/o365/create.json"))

    WebMock.stub(:get, "https://graph.microsoft.com/v1.0/users/dev%40acaprojects.com/calendars")
      .to_return(body: File.read("./spec/fixtures/calendars/o365/show.json"))

    # Create event

    req_body = EventsHelper.create_event_input

    created_event = JSON.parse(client.post(EVENTS_BASE, headers: headers, body: req_body).body)
    created_event_id = created_event["id"].to_s
    WebMock.stub(:get, /^https:\/\/graph\.microsoft\.com\/v1\.0\/users\/[^\/]*\/calendar\/calendarView\?.*/)
      .to_return(EventsHelper.event_query_response(created_event_id))

    WebMock.stub(:patch, "https://graph.microsoft.com/v1.0/users/room1%40example.com/calendar/events/AAMkADE3YmQxMGQ2LTRmZDgtNDljYy1hNDg1LWM0NzFmMGI0ZTQ3YgBGAAAAAADFYQb3DJ_xSJHh14kbXHWhBwB08dwEuoS_QYSBDzuv558sAAAAAAENAAB08dwEuoS_QYSBDzuv558sAACGVOwUAAA%3D").to_return(body: File.read("./spec/fixtures/events/o365/update_with_accepted.json"))

    # ensure the user has permissions to update the event
    system_id = "sys-rJQQlR4Cn7"

    # approve
    WebMock.stub(:post, "https://graph.microsoft.com/v1.0/users/room1%40example.com/calendar/events/AAMkADE3YmQxMGQ2LTRmZDgtNDljYy1hNDg1LWM0NzFmMGI0ZTQ3YgBGAAAAAADFYQb3DJ_xSJHh14kbXHWhBwB08dwEuoS_QYSBDzuv558sAAAAAAENAAB08dwEuoS_QYSBDzuv558sAACGVOwUAAA%3D/accept")
      .to_return({sucess: true}.to_json)

    resp = client.post("#{EVENTS_BASE}/#{created_event["id"]}/approve?system_id=#{system_id}", headers: headers)
    resp.success?.should eq true
  end

  it "#reject marks room as declined" do
    EventsHelper.stub_create_endpoints

    WebMock.stub(:patch, "https://graph.microsoft.com/v1.0/users/room1%40example.com/calendar/events/")
      .to_return(GuestsHelper.mock_event_query_json)

    WebMock.stub(:get, "https://graph.microsoft.com/v1.0/users/room1%40example.com/calendar/events/AAMkADE3YmQxMGQ2LTRmZDgtNDljYy1hNDg1LWM0NzFmMGI0ZTQ3YgBGAAAAAADFYQb3DJ_xSJHh14kbXHWhBwB08dwEuoS_QYSBDzuv558sAAAAAAENAAB08dwEuoS_QYSBDzuv558sAACGVOwUAAA%3D")
      .to_return(body: File.read("./spec/fixtures/events/o365/create.json"))

    WebMock.stub(:get, "https://graph.microsoft.com/v1.0/users/dev%40acaprojects.com/calendars")
      .to_return(body: File.read("./spec/fixtures/calendars/o365/show.json"))

    # Create event
    req_body = EventsHelper.create_event_input
    evt_resp = client.post(EVENTS_BASE, headers: headers, body: req_body)
    created_event = JSON.parse(evt_resp.body)
    created_event_id = created_event["id"].to_s
    WebMock.stub(:get, /^https:\/\/graph\.microsoft\.com\/v1\.0\/users\/[^\/]*\/calendar\/calendarView\?.*/)
      .to_return(EventsHelper.event_query_response(created_event_id))

    # reject
    WebMock.stub(:post, "https://graph.microsoft.com/v1.0/users/room1%40example.com/calendar/events/AAMkADE3YmQxMGQ2LTRmZDgtNDljYy1hNDg1LWM0NzFmMGI0ZTQ3YgBGAAAAAADFYQb3DJ_xSJHh14kbXHWhBwB08dwEuoS_QYSBDzuv558sAAAAAAENAAB08dwEuoS_QYSBDzuv558sAACGVOwUAAA%3D/decline")
      .to_return(body: {success: true}.to_json)

    system_id = "sys-rJQQlR4Cn7"
    resp = client.post("#{EVENTS_BASE}/#{created_event["id"]}/reject?system_id=#{system_id}", headers: headers)
    resp.success?.should eq true
  end

  describe "#guest_list" do
    it "lists guests for an event & guest_checkin checks them in" do
      EventsHelper.stub_create_endpoints

      WebMock.stub(:get, "https://graph.microsoft.com/v1.0/users/room1%40example.com/calendar/events/AAMkADE3YmQxMGQ2LTRmZDgtNDljYy1hNDg1LWM0NzFmMGI0ZTQ3YgBGAAAAAADFYQb3DJ_xSJHh14kbXHWhBwB08dwEuoS_QYSBDzuv558sAAAAAAENAAB08dwEuoS_QYSBDzuv558sAACGVOwUAAA%3D")
        .to_return(body: File.read("./spec/fixtures/events/o365/create.json"))

      # Create event

      req_body = EventsHelper.create_event_input
      created_event = JSON.parse(client.post(EVENTS_BASE, headers: headers, body: req_body).body)
      created_event_id = created_event["id"].to_s

      WebMock.stub(:get, /^https:\/\/graph\.microsoft\.com\/v1\.0\/users\/[^\/]*\/calendar\/calendarView\?.*/)
        .to_return(EventsHelper.event_query_response(created_event_id))

      # guest_list
      client.get("#{EVENTS_BASE}/#{created_event_id}/guests?system_id=sys-rJQQlR4Cn7", headers: headers)
      # guests.should eq(EventsHelper.guests_list_output)
      # guests.to_s.includes?(%("id" => "sys-rJQQlR4Cn7"))

      evt_meta = EventMetadata.find_by(event_id: created_event_id)
      guests = evt_meta.attendees.map(&.guest.not_nil!)
      guests.map(&.name).should eq(["John", "dev@acaprojects.onmicrosoft.com"])

      # guest_checkin via system
      resp = client.post("#{EVENTS_BASE}/#{created_event_id}/guests/jon@example.com/checkin?system_id=sys-rJQQlR4Cn7", headers: headers).body
      checked_in_guest = JSON.parse(resp)
      checked_in_guest["checked_in"].should eq(true)

      # guest_checkin via system state = false
      checked_in_guest = JSON.parse(client.post("#{EVENTS_BASE}/#{created_event_id}/guests/jon@example.com/checkin?state=false&system_id=sys-rJQQlR4Cn7", headers: headers).body)
      checked_in_guest["checked_in"].should eq(false)

      # guest_checkin via guest_token
      body = client.post("#{EVENTS_BASE}/#{created_event_id}/guests/jon@example.com/checkin?system_id=sys-rJQQlR4Cn7", headers: Mock::Headers.office365_guest(created_event_id, "sys-rJQQlR4Cn7")).body
      checked_in_guest = JSON.parse(body)
      checked_in_guest["checked_in"].should eq(true)

      # guest_checkin via guest_token state = false
      checked_in_guest = JSON.parse(client.post("#{EVENTS_BASE}/#{created_event_id}/guests/jon@example.com/checkin?state=false&system_id=sys-rJQQlR4Cn7", headers: Mock::Headers.office365_guest(created_event_id, "sys-rJQQlR4Cn7")).body)
      checked_in_guest["checked_in"].should eq(false)
    end

    pending "lists guests for an event that is an recurring instance & guest_checkin checks them in" do
      EventsHelper.stub_create_endpoints

      WebMock.stub(:get, "https://graph.microsoft.com/v1.0/users/dev@acaprojects.com/calendar/events/AAMkADE3YmQxMGQ2LTRmZDgtNDljYy1hNDg1LWM0NzFmMGI0ZTQ3YgBGAAAAAADFYQb3DJ_xSJHh14kbXHWhBwB08dwEuoS_QYSBDzuv558sAAAAAAENAAB08dwEuoS_QYSBDzuv558sAACGVOwUAAA=")
        .to_return(body: File.read("./spec/fixtures/events/o365/show_recurring.json"))

      WebMock.stub(:get, "https://graph.microsoft.com/v1.0/users/dev@acaprojects.com/calendar/events/event_instance_of_recurrence_id")
        .to_return(body: File.read("./spec/fixtures/events/o365/show_recurring.json"))

      WebMock.stub(:get, "https://graph.microsoft.com/v1.0/users/room1%40example.com/calendar/events/event_instance_of_recurrence_id")
        .to_return(body: File.read("./spec/fixtures/events/o365/show_instance_recurring.json"))

      # Create event which will create metadata with id that we'll use as seriesMasterId

      req_body = EventsHelper.create_event_input

      created_event = JSON.parse(client.post(EVENTS_BASE, headers: headers, body: req_body.to_s).body)
      created_event_id = created_event["id"].to_s

      WebMock.stub(:get, /^https:\/\/graph\.microsoft\.com\/v1\.0\/users\/[^\/]*\/calendar\/calendarView\?.*/)
        .to_return(EventsHelper.event_query_response(created_event_id))

      event_instance_id = "event_instance_of_recurrence_id"
      # Metadata should not exist for this event
      EventMetadata.query.find({event_id: event_instance_id}).should eq(nil)

      # guest_list
      guests = client.get("#{EVENTS_BASE}/#{event_instance_id}/guests?system_id=sys-rJQQlR4Cn7", headers: headers).body
      guests.includes?(%("email": "amit@redant.com.au"))

      # guest_checkin via system
      checked_in_guest = JSON.parse client.post("#{EVENTS_BASE}/#{event_instance_id}/guests/jon@example.com/checkin?system_id=sys-rJQQlR4Cn7", headers: headers).body
      checked_in_guest["checked_in"].should eq(true)

      # We should have created meta by migrating from master event meta
      meta_after_checkin = EventMetadata.query.find!({event_id: event_instance_id})
      master_event_id = "AAMkADE3YmQxMGQ2LTRmZDgtNDljYy1hNDg1LWM0NzFmMGI0ZTQ3YgBGAAAAAADFYQb3DJ_xSJHh14kbXHWhBwB08dwEuoS_QYSBDzuv558sAAAAAAENAAB08dwEuoS_QYSBDzuv558sAACGVOwUAAA="
      master_meta = EventMetadata.query.find!({event_id: master_event_id})
      meta_after_checkin.ext_data.should eq(master_meta.ext_data)
      meta_after_checkin.attendees.count.should eq(master_meta.attendees.count)

      # guest_checkin via system state = false
      checked_in_guest = JSON.parse client.post("#{EVENTS_BASE}/#{event_instance_id}/guests/jon@example.com/checkin?state=false&system_id=sys-rJQQlR4Cn7", headers: headers).body
      checked_in_guest["checked_in"].should eq(false)

      # guest_checkin via guest_token
      checked_in_guest = JSON.parse client.post("#{EVENTS_BASE}/#{event_instance_id}/guests/jon@example.com/checkin", headers: Mock::Headers.office365_guest(event_instance_id, "sys-rJQQlR4Cn7")).body
      checked_in_guest["checked_in"].should eq(true)

      # guest_checkin via guest_token state = false
      checked_in_guest = JSON.parse client.post("#{EVENTS_BASE}/#{event_instance_id}/guests/jon@example.com/checkin?state=false", headers: Mock::Headers.office365_guest(event_instance_id, "sys-rJQQlR4Cn7")).body
      checked_in_guest["checked_in"].should eq(false)
    end
  end

  describe "extension_data" do
    it "updates extension_data in the database" do
      WebMock.stub(:get, "https://graph.microsoft.com/v1.0/users/room1%40example.com/calendar/events/AAMkADE3YmQxMGQ2LTRmZDgtNDljYy1hNDg1LWM0NzFmMGI0ZTQ3YgBGAAAAAADFYQb3DJ_xSJHh14kbXHWhBwB08dwEuoS_QYSBDzuv558sAAAAAAENAAB08dwEuoS_QYSBDzuv558sAACGVOwUAAA%3D")
        .to_return(body: File.read("./spec/fixtures/events/o365/create.json"))
      WebMock.stub(:get, "https://graph.microsoft.com/v1.0/users/dev%40acaprojects.onmicrosoft.com/calendar/calendarView?startDateTime=2020-08-26T14%3A00%3A00-00%3A00&endDateTime=2020-08-27T13%3A59%3A59-00%3A00&%24filter=iCalUId+eq+%27040000008200E00074C5B7101A82E008000000006DE2E3761F8AD6010000000000000000100000009CCCDBB1F09DE74D8B157797D97F6A10%27&%24top=10000")
        .to_return(body: File.read("./spec/fixtures/events/o365/events_query.json"))

      tenant = get_tenant
      event = EventMetadatasHelper.create_event(
        tenant_id: tenant.id,
        id: "AAMkADE3YmQxMGQ2LTRmZDgtNDljYy1hNDg1LWM0NzFmMGI0ZTQ3YgBGAAAAAADFYQb3DJ_xSJHh14kbXHWhBwB08dwEuoS_QYSBDzuv558sAAAAAAENAAB08dwEuoS_QYSBDzuv558sAACGVOwUAAA=",
        event_start: 20.minutes.from_now.to_unix,
        event_end: 40.minutes.from_now.to_unix,
        system_id: "sys-rJQQlR4Cn7",
        room_email: "room1@example.com",
        ext_data: JSON.parse({"magic_number": 77}.to_json),
        ical_uid: "040000008200E00074C5B7101A82E008000000006DE2E3761F8AD6010000000000000000100000009CCCDBB1F09DE74D8B157797D97F6A10"
      )

      update_body = {
        "count" => 2,
      }.to_json

      request = client.patch(
        "#{EVENTS_BASE}/#{event.event_id}/metadata/#{event.system_id}",
        headers: headers,
        body: update_body
      )
      request.status_code.should eq(200)

      request_body = JSON.parse(request.body)
      request_body["magic_number"].should eq(77)
      request_body["count"].should eq(2)

      db_event = EventMetadata.where(event_id: event.event_id).to_a.first
      db_event.ext_data.not_nil!["magic_number"].should eq(77)
      db_event.ext_data.not_nil!["count"].should eq(2)
    end

    it "returnes extension_data from the database" do
      WebMock.stub(:post, "https://graph.microsoft.com/v1.0/%24batch")
        .to_return(body: File.read("./spec/fixtures/events/o365/batch_index.json"))

      tenant = get_tenant
      event = EventMetadatasHelper.create_event(
        tenant_id: tenant.id,
        id: "AAMkADE3YmQxMGQ2LTRmZDgtNDljYy1hNDg1LWM0NzFmMGI0ZTQ3YgBGAAAAAADFYQb3DJ_xSJHh14kbXHWhBwB08dwEuoS_QYSBDzuv558sAAAAAAENAAB08dwEuoS_QYSBDzuv558sAAB8_ORMAAA=",
        ical_uid: "040000008200E00074C5B7101A82E008000000008CD0441F4E7FD60100000000000000001000000087A54520ECE5BD4AA552D826F3718E7F",
        event_start: 20.minutes.from_now.to_unix,
        event_end: 40.minutes.from_now.to_unix,
        system_id: "sys-rJQQlR4Cn7",
        room_email: "room1@example.com",
        ext_data: JSON.parse({"magic_number": 77}.to_json)
      )

      request = client.get("#{EVENTS_BASE}?period_start=#{event.event_start}&period_end=#{event.event_end}", headers: headers)
      request.status_code.should eq(200)

      request_body = JSON.parse(request.body)
      request_body[0]["extension_data"]["magic_number"].should eq(77)
    end
  end

  describe "#approve_all" do
    it "approves all events" do
      EventsHelper.stub_create_endpoints

      WebMock.stub(:get, "https://graph.microsoft.com/v1.0/users/room1%40example.com/calendar/events/AAMkADE3YmQxMGQ2LTRmZDgtNDljYy1hNDg1LWM0NzFmMGI0ZTQ3YgBGAAAAAADFYQb3DJ_xSJHh14kbXHWhBwB08dwEuoS_QYSBDzuv558sAAAAAAENAAB08dwEuoS_QYSBDzuv558sAACGVOwUAAA%3D")
        .to_return(body: File.read("./spec/fixtures/events/o365/create.json"))

      WebMock.stub(:get, "https://graph.microsoft.com/v1.0/users/dev%40acaprojects.com/calendars")
        .to_return(body: File.read("./spec/fixtures/calendars/o365/show.json"))

      # Create event

      req_body = EventsHelper.create_event_input

      created_event = JSON.parse(client.post(EVENTS_BASE, headers: headers, body: req_body).body)
      created_event_id = created_event["id"].to_s
      WebMock.stub(:get, /^https:\/\/graph\.microsoft\.com\/v1\.0\/users\/[^\/]*\/calendar\/calendarView\?.*/)
        .to_return(EventsHelper.event_query_response(created_event_id))

      WebMock.stub(:patch, "https://graph.microsoft.com/v1.0/users/room1%40example.com/calendar/events/AAMkADE3YmQxMGQ2LTRmZDgtNDljYy1hNDg1LWM0NzFmMGI0ZTQ3YgBGAAAAAADFYQb3DJ_xSJHh14kbXHWhBwB08dwEuoS_QYSBDzuv558sAAAAAAENAAB08dwEuoS_QYSBDzuv558sAAB8_ORMAAA%3D").to_return(body: File.read("./spec/fixtures/events/o365/update_with_accepted.json"))

      WebMock.stub(:post, "https://graph.microsoft.com/v1.0/%24batch")
        .to_return(body: File.read("./spec/fixtures/events/o365/batch_index.json"))

      # ensure the user has permissions to update the event
      system_id = "sys-rJQQlR4Cn7"

      # approve
      WebMock.stub(:post, "https://graph.microsoft.com/v1.0/users/room1%40example.com/calendar/events/#{URI.encode_path(created_event_id)}/accept")
        .to_return({sucess: true}.to_json)

      starting = (Time.unix(created_event["event_start"].as_i) - 20.minutes).to_unix
      ending = (Time.unix(created_event["event_end"].as_i) + 20.minutes).to_unix

      request = client.post("#{EVENTS_BASE}/approve_all?system_ids=#{system_id}&period_start=#{starting}&period_end=#{ending}", headers: headers)
      request.status_code.should eq(200)
      request_body = Array(String).from_json(request.body)
      request_body[0].should eq(created_event_id)
    end
  end

  describe "#history" do
    before_each do
      History.clear
    end

    it "returns history for events in the specified period" do
      tenant = get_tenant
      event_start = 10.minutes.from_now.to_unix
      event_end = 30.minutes.from_now.to_unix

      # Create event metadata
      event = EventMetadatasHelper.create_event(
        tenant.id,
        event_start: event_start,
        event_end: event_end,
        system_id: "sys-test-123"
      )

      # Create history records for the event
      History.create!(
        resource_type: "event",
        resource_id: event.event_id,
        action: "created",
        changed_fields: [] of String
      )
      History.create!(
        resource_type: "event",
        resource_id: event.event_id,
        action: "updated",
        changed_fields: ["event_start", "event_end"]
      )

      # Query history
      response = client.get(
        "#{EVENTS_BASE}/history?period_start=#{event_start - 60}&period_end=#{event_end + 60}",
        headers: headers
      )
      response.status_code.should eq(200)

      histories = Array(History).from_json(response.body)
      histories.size.should eq(2)
      histories.map(&.action).should contain("created")
      histories.map(&.action).should contain("updated")
    end

    it "filters history by system_ids" do
      tenant = get_tenant
      event_start = 10.minutes.from_now.to_unix
      event_end = 30.minutes.from_now.to_unix

      # Create events in different systems
      event1 = EventMetadatasHelper.create_event(
        tenant.id,
        event_start: event_start,
        event_end: event_end,
        system_id: "sys-test-aaa"
      )
      event2 = EventMetadatasHelper.create_event(
        tenant.id,
        event_start: event_start,
        event_end: event_end,
        system_id: "sys-test-bbb"
      )

      # Create history for both events
      History.create!(resource_type: "event", resource_id: event1.event_id, action: "created", changed_fields: [] of String)
      History.create!(resource_type: "event", resource_id: event2.event_id, action: "created", changed_fields: [] of String)

      # Query history filtered by system_id
      response = client.get(
        "#{EVENTS_BASE}/history?period_start=#{event_start - 60}&period_end=#{event_end + 60}&system_ids=sys-test-aaa",
        headers: headers
      )
      response.status_code.should eq(200)

      histories = Array(History).from_json(response.body)
      histories.size.should eq(1)
      histories.first.resource_id.should eq(event1.event_id)
    end

    it "returns empty array when no events in period" do
      tenant = get_tenant
      past_start = 2.hours.ago.to_unix
      past_end = 1.hour.ago.to_unix

      response = client.get(
        "#{EVENTS_BASE}/history?period_start=#{past_start}&period_end=#{past_end}",
        headers: headers
      )
      response.status_code.should eq(200)

      histories = Array(History).from_json(response.body)
      histories.size.should eq(0)
    end

    it "returns history matching by ical_uid" do
      tenant = get_tenant
      event_start = 10.minutes.from_now.to_unix
      event_end = 30.minutes.from_now.to_unix

      event = EventMetadatasHelper.create_event(
        tenant.id,
        event_start: event_start,
        event_end: event_end,
        ical_uid: "test-ical-uid-12345"
      )

      # Create history using ical_uid as resource_id (as might happen with some calendar providers)
      History.create!(resource_type: "event", resource_id: event.ical_uid, action: "updated", changed_fields: ["ext_data.notes"])

      response = client.get(
        "#{EVENTS_BASE}/history?period_start=#{event_start - 60}&period_end=#{event_end + 60}",
        headers: headers
      )
      response.status_code.should eq(200)

      histories = Array(History).from_json(response.body)
      histories.size.should eq(1)
      histories.first.resource_id.should eq(event.ical_uid)
      histories.first.changed_fields.should eq(["ext_data.notes"])
    end
  end

  describe "#clashing_assets" do
    it "returns clashing system_ids for overlapping events" do
      tenant = get_tenant
      event_start = 10.minutes.from_now.to_unix
      event_end = 30.minutes.from_now.to_unix

      # Create events with different system_ids
      EventMetadatasHelper.create_event(tenant.id, system_id: "sys-1234", event_start: event_start, event_end: event_end)
      EventMetadatasHelper.create_event(tenant.id, system_id: "sys-5678", event_start: event_start + 5, event_end: event_end + 5)
      EventMetadatasHelper.create_event(tenant.id, system_id: "sys-9999", event_start: event_end + 100, event_end: event_end + 200)

      clashing_event_body = {
        event_start: event_start,
        event_end:   event_end,
        attendees:   [] of String,
        private:     false,
        all_day:     false,
      }.to_json

      response = client.post(
        "#{EVENTS_BASE}/clashing-assets",
        headers: headers,
        body: clashing_event_body
      )
      response.status_code.should eq(200)

      clashing = Array(String).from_json(response.body)
      clashing.size.should eq(2)
      clashing.should contain("sys-1234")
      clashing.should contain("sys-5678")
      clashing.should_not contain("sys-9999")
    end

    it "returns only clashing system_ids from provided system_id" do
      tenant = get_tenant
      event_start = 10.minutes.from_now.to_unix
      event_end = 30.minutes.from_now.to_unix

      EventMetadatasHelper.create_event(tenant.id, system_id: "sys-1234", event_start: event_start, event_end: event_end)
      EventMetadatasHelper.create_event(tenant.id, system_id: "sys-5678", event_start: event_start, event_end: event_end)

      clashing_event_body = {
        event_start: event_start,
        event_end:   event_end,
        system_id:   "sys-1234",
        attendees:   [] of String,
        private:     false,
        all_day:     false,
      }.to_json

      response = client.post(
        "#{EVENTS_BASE}/clashing-assets",
        headers: headers,
        body: clashing_event_body
      )
      response.status_code.should eq(200)

      clashing = Array(String).from_json(response.body)
      clashing.size.should eq(1)
      clashing.should contain("sys-1234")
      clashing.should_not contain("sys-5678")
    end

    it "returns available system_ids when return_available is true" do
      tenant = get_tenant
      event_start = 10.minutes.from_now.to_unix
      event_end = 30.minutes.from_now.to_unix

      EventMetadatasHelper.create_event(tenant.id, system_id: "sys-1234", event_start: event_start, event_end: event_end)

      clashing_event_body = {
        event_start: event_start,
        event_end:   event_end,
        system_id:   "sys-1234",
        attendees:   [] of String,
        private:     false,
        all_day:     false,
      }.to_json

      response = client.post(
        "#{EVENTS_BASE}/clashing-assets?return_available=true",
        headers: headers,
        body: clashing_event_body
      )
      response.status_code.should eq(200)

      available = Array(String).from_json(response.body)
      available.should_not contain("sys-1234")
    end

    it "returns clash times when include_clash_time is true" do
      tenant = get_tenant
      event_start = 10.minutes.from_now.to_unix
      event_end = 30.minutes.from_now.to_unix

      EventMetadatasHelper.create_event(tenant.id, system_id: "sys-1234", event_start: event_start, event_end: event_end)

      clashing_event_body = {
        event_start: event_start,
        event_end:   event_end,
        attendees:   [] of String,
        private:     false,
        all_day:     false,
      }.to_json

      response = client.post(
        "#{EVENTS_BASE}/clashing-assets?include_clash_time=true",
        headers: headers,
        body: clashing_event_body
      )
      response.status_code.should eq(200)

      clashing = Array(NamedTuple(system_id: String, event_start: Int64, event_end: Int64)).from_json(response.body)
      clashing.size.should eq(1)
      clashing.first[:system_id].should eq("sys-1234")
      clashing.first[:event_start].should eq(event_start)
      clashing.first[:event_end].should eq(event_end)
    end

    it "excludes cancelled events from clashing results" do
      tenant = get_tenant
      event_start = 10.minutes.from_now.to_unix
      event_end = 30.minutes.from_now.to_unix

      EventMetadatasHelper.create_event(tenant.id, system_id: "sys-1234", event_start: event_start, event_end: event_end)
      cancelled_event = EventMetadatasHelper.create_event(tenant.id, system_id: "sys-5678", event_start: event_start, event_end: event_end)
      cancelled_event.cancelled = true
      cancelled_event.save!

      clashing_event_body = {
        event_start: event_start,
        event_end:   event_end,
        attendees:   [] of String,
        private:     false,
        all_day:     false,
      }.to_json

      response = client.post(
        "#{EVENTS_BASE}/clashing-assets",
        headers: headers,
        body: clashing_event_body
      )
      response.status_code.should eq(200)

      clashing = Array(String).from_json(response.body)
      clashing.size.should eq(1)
      clashing.should contain("sys-1234")
      clashing.should_not contain("sys-5678")
    end
  end

  describe "signal payloads", tags: "PPT-2375" do
    it "#notify_change emits staff/event/changed signal when only the host changes" do
      # Create a ControlSystem in the database
      system_id = "sys-host-change-test"
      # Cleanup any leftover from a previous run
      PlaceOS::Model::ControlSystem.find?(system_id).try(&.delete)
      test_system = PlaceOS::Model::Generator.control_system
      test_system.id = system_id
      test_system.save!

      # Create EventMetadata with initial host A
      event_id = "evt-host-change-001"
      ical_uid = "ical-host-change-001"
      event_start = Time.utc(2024, 6, 1, 9, 0, 0).to_unix
      event_end = Time.utc(2024, 6, 1, 10, 0, 0).to_unix
      initial_host = "host-a@example.com"

      tenant = get_tenant
      EventMetadata.create!(
        tenant_id: tenant.id,
        system_id: system_id,
        event_id: event_id,
        host_email: initial_host,
        resource_calendar: "test-room@example.com",
        event_start: event_start,
        event_end: event_end,
        ical_uid: ical_uid,
      )

      # Notify a change where only the host changed (time and room are identical)
      new_host = "host-b@example.com"
      event_body = %({
        "event_start": #{event_start},
        "event_end": #{event_end},
        "id": "#{event_id}",
        "host": "#{new_host}",
        "ical_uid": "#{ical_uid}",
        "attendees": [],
        "private": false,
        "all_day": false
      })

      resp = client.post(
        "#{EVENTS_BASE}/notify/updated/#{system_id}/#{event_id}",
        headers: headers,
        body: event_body
      )
      resp.status_code.should eq(202)

      # Signal MUST be emitted because the host changed
      signals = SignalSpy.received("placeos/staff/event/changed", &.["system_id"]?.==(system_id))
      signals.size.should be >= 1
      payload = signals.last.payload
      payload["action"].as_s.should eq "update"
      payload["previous_host_email"].as_s.should eq initial_host
      payload["host"].as_s.should eq new_host
    end

    it "#notify_change ignores the stale room-mailbox echo but never the master copy" do
      system_id = "sys-mirror-echo-test"

      # Signals are emitted from spawned fibres, so one belonging to an earlier
      # example can still be in flight when this one starts and be received
      # here. This example asserts on exact counts, so it counts only the
      # signals it caused -- identified by its own dedicated system.
      channel = "placeos/staff/event/changed"
      ours = ->(payload : JSON::Any) { payload["system_id"]? == system_id }

      PlaceOS::Model::ControlSystem.find?(system_id).try(&.delete)
      test_system = PlaceOS::Model::Generator.control_system
      test_system.id = system_id
      test_system.save!

      # Organizer and room copies share one ical_uid -> same metadata record.
      master_event_id = "evt-mirror-master"
      room_event_id = "evt-mirror-room"
      ical_uid = "ical-mirror-001"
      host = "host@example.com"
      room = "test-room@example.com"
      wed = Time.utc(2024, 6, 1, 9, 0, 0).to_unix
      wed_end = Time.utc(2024, 6, 1, 10, 0, 0).to_unix
      thu = Time.utc(2024, 6, 2, 9, 0, 0).to_unix
      thu_end = Time.utc(2024, 6, 2, 10, 0, 0).to_unix
      fri = Time.utc(2024, 6, 3, 9, 0, 0).to_unix
      fri_end = Time.utc(2024, 6, 3, 10, 0, 0).to_unix

      tenant = get_tenant
      EventMetadata.create!(
        tenant_id: tenant.id,
        system_id: system_id,
        event_id: master_event_id,
        host_email: host,
        resource_calendar: room,
        event_start: wed,
        event_end: wed_end,
        ical_uid: ical_uid,
      )

      event_body = ->(id : String, starting : Int64, ending : Int64) do
        %({"event_start": #{starting}, "event_end": #{ending}, "id": "#{id}", "host": "#{host}", "ical_uid": "#{ical_uid}", "attendees": [], "private": false, "all_day": false})
      end

      # 1) Organizer/master copy moves the event Wed -> Thu: a real change.
      client.post("#{EVENTS_BASE}/notify/updated/#{system_id}/#{master_event_id}",
        headers: headers, body: event_body.call(master_event_id, thu, thu_end)).status_code.should eq(202)
      signals = SignalSpy.received(channel, &ours)
      signals.size.should eq 1
      first = signals.last.payload
      first["event_start"].as_i64.should eq thu
      first["previous_event_start"].as_i64.should eq wed

      # A signal from an earlier example's spawned fibre can still be in flight
      # and land here. Stand one in deliberately: the counts below are only
      # meaningful if a signal for another system is not mistaken for ours.
      SignalSpy.publish(channel, {system_id: "sys-unrelated-example", event_id: "evt-unrelated"})

      # 2) Room copy lags and reports the OLD time (Wed): the stale echo that must
      #    now be ignored.
      client.post("#{EVENTS_BASE}/notify/updated/#{system_id}/#{room_event_id}",
        headers: headers, body: event_body.call(room_event_id, wed, wed_end)).status_code.should eq(202)
      sleep 100.milliseconds

      SignalSpy.received(channel, 2, wait: 0.seconds, &ours).size.should eq 1 # no reversed signal emitted
      EventMetadata.find_by(ical_uid: ical_uid).event_start.should eq thu     # record not corrupted

      # 3) A further master-copy change (Thu -> Fri) within the window is a real
      #    edit and must still emit — the guard only targets mirror copies.
      client.post("#{EVENTS_BASE}/notify/updated/#{system_id}/#{master_event_id}",
        headers: headers, body: event_body.call(master_event_id, fri, fri_end)).status_code.should eq(202)
      signals = SignalSpy.received(channel, 2, &ours)
      signals.size.should eq 2
      last = signals.last.payload
      last["event_start"].as_i64.should eq fri
      last["previous_event_start"].as_i64.should eq thu
    end
  end

  # Office365 will not let the organiser of a meeting change, so a host
  # reassignment made in the front end is recorded against the event metadata
  # instead.  Both that and an organiser change reported by Office365 have to
  # surface as a host change on the signal (PPT-2375).
  describe "host reassignment", tags: "PPT-2375" do
    system_id = "sys-rJQQlR4Cn7"
    organiser = "dev@acaprojects.onmicrosoft.com"
    # an attendee of the event, used where the requester must not be the host
    requester = "jon@example.com"

    changed = "placeos/staff/event/changed"
    attending = "placeos/staff/guest/attending"

    # Creates an event and returns {event_id, bodies PATCHed upstream}.
    # Signals and PATCHes are captured from here on; WebMock matches the first
    # stub registered, so the PATCH stub has to go in ahead of the shared ones.
    create_event = ->(one_off : Bool) do
      WebMock.reset
      patch_bodies = [] of String
      WebMock.stub(:patch, "https://graph.microsoft.com/v1.0/users/dev%40acaprojects.onmicrosoft.com/calendar/events/AAMkADE3YmQxMGQ2LTRmZDgtNDljYy1hNDg1LWM0NzFmMGI0ZTQ3YgBGAAAAAADFYQb3DJ_xSJHh14kbXHWhBwB08dwEuoS_QYSBDzuv558sAAAAAAENAAB08dwEuoS_QYSBDzuv558sAACGVOwUAAA%3D")
        .to_return do |request|
          patch_bodies << (request.body.try(&.gets_to_end) || "")
          HTTP::Client::Response.new(200, body: File.read("./spec/fixtures/events/o365/update.json"))
        end
      # the shared fixtures are a recurring series, which cannot be moved
      EventsHelper.stub_one_off_event if one_off
      EventsHelper.stub_event_tokens
      EventsHelper.stub_update_endpoints

      created = JSON.parse(client.post(EVENTS_BASE, headers: headers, body: EventsHelper.create_event_input).body).as_h
      event_id = created["id"].to_s
      EventsHelper.stub_room_event_query(event_id)

      sleep 100.milliseconds # the create's signals are not part of the example
      SignalSpy.clear
      patch_bodies.clear
      {event_id, patch_bodies}
    end

    it "reports extension_data.host_override as the host" do
      event_id, _ = create_event.call(false)

      new_host = "new-host@example.com"
      resp = client.patch("#{EVENTS_BASE}/#{event_id}?system_id=#{system_id}", headers: headers,
        body: EventsHelper.reassign_host_input(host_override: new_host))
      resp.status_code.should eq(200)
      sleep 100.milliseconds

      payload = SignalSpy.received(changed).last.payload
      payload["host"].as_s.should eq new_host
      payload["previous_host_email"].as_s.should eq organiser
      # the mailbox the event actually lives on is still reported
      payload["organiser_email"].as_s.should eq organiser

      # a later edit that does not touch the host is not a reassignment
      SignalSpy.clear
      client.patch("#{EVENTS_BASE}/#{event_id}?system_id=#{system_id}", headers: headers,
        body: EventsHelper.reassign_host_input(host_override: new_host)).status_code.should eq(200)
      sleep 100.milliseconds

      payload = SignalSpy.received(changed).last.payload
      payload["host"].as_s.should eq new_host
      payload["previous_host_email"].as_s.should eq new_host
    end

    it "moves the meeting to the new host's calendar when the host field changes" do
      event_id, _ = create_event.call(true)
      new_host = "another-host@example.com"
      EventsHelper.stub_calendar_write_access(new_host)

      # Office365 cannot change a meeting's organiser, so this is what a person
      # does in Outlook: cancel the meeting and send it again from the new host
      cancelled = [] of String
      WebMock.stub(:delete, "https://graph.microsoft.com/v1.0/users/dev%40acaprojects.onmicrosoft.com/calendar/events/#{URI.encode_path_segment(event_id)}")
        .to_return do |request|
          cancelled << (request.path || "")
          HTTP::Client::Response.new(204, body: "")
        end
      resent = [] of String
      moved_event_id = "evt-moved-to-another-host"
      WebMock.stub(:post, "https://graph.microsoft.com/v1.0/users/#{URI.encode_path_segment(new_host)}/calendar/events")
        .to_return do |request|
          resent << (request.body.try(&.gets_to_end) || "")
          HTTP::Client::Response.new(201, body: EventsHelper.mock_event_id(moved_event_id, "ical-moved-001", recurring: false, organizer: new_host).to_json)
        end

      before = EventMetadata.find_by(event_id: event_id)
      resp = client.patch("#{EVENTS_BASE}/#{event_id}?system_id=#{system_id}", headers: headers,
        body: EventsHelper.reassign_host_input(host: new_host))
      resp.status_code.should eq(200)
      sleep 100.milliseconds

      cancelled.size.should eq 1
      resent.size.should eq 1
      # the room is invited by the new meeting, and the previous host is not,
      # as the attendees sent no longer list them
      invited = JSON.parse(resent.first)["attendees"].as_a.map { |attendee| attendee["emailAddress"]["address"].as_s.downcase }
      invited.should contain "room1@example.com"
      invited.should_not contain organiser

      # the meeting keeps its identity in PlaceOS: same metadata record, so
      # visitors, check-in state and extension data survive the move
      after = EventMetadata.find!(before.id.not_nil!)
      after.host_email.should eq new_host
      after.event_id.should eq moved_event_id
      after.ical_uid.should eq "ical-moved-001"
      after.attendees.to_a.size.should eq before.attendees.to_a.size

      payload = SignalSpy.received(changed).last.payload
      payload["host"].as_s.should eq new_host
      payload["organiser_email"].as_s.should eq new_host
      payload["previous_host_email"].as_s.should eq organiser
    end

    it "keeps the previous host in the moved meeting when the attendees sent still list them" do
      event_id, _ = create_event.call(true)
      new_host = "another-host@example.com"
      EventsHelper.stub_calendar_write_access(new_host)
      WebMock.stub(:delete, "https://graph.microsoft.com/v1.0/users/dev%40acaprojects.onmicrosoft.com/calendar/events/#{URI.encode_path_segment(event_id)}")
        .to_return(status: 204, body: "")
      resent = [] of String
      WebMock.stub(:post, "https://graph.microsoft.com/v1.0/users/#{URI.encode_path_segment(new_host)}/calendar/events")
        .to_return do |request|
          resent << (request.body.try(&.gets_to_end) || "")
          HTTP::Client::Response.new(201, body: EventsHelper.mock_event_id("evt-moved-with-old-host", "ical-moved-002", recurring: false, organizer: new_host).to_json)
        end

      resp = client.patch("#{EVENTS_BASE}/#{event_id}?system_id=#{system_id}", headers: headers,
        body: EventsHelper.reassign_host_input(host: new_host, extra_attendee: organiser))
      resp.status_code.should eq(200)

      resent.size.should eq 1
      invited = JSON.parse(resent.first)["attendees"].as_a.map { |attendee| attendee["emailAddress"]["address"].as_s.downcase }
      invited.should contain organiser
      invited.should contain new_host
    end

    it "supersedes a reassignment when the meeting moves to the new host" do
      event_id, _ = create_event.call(true)

      # a meeting hosted by someone other than the mailbox that owns it
      stand_in = "stand-in-host@example.com"
      client.patch("#{EVENTS_BASE}/#{event_id}?system_id=#{system_id}", headers: headers,
        body: EventsHelper.reassign_host_input(host_override: stand_in)).status_code.should eq(200)
      sleep 100.milliseconds
      host_override_of = ->(meta : EventMetadata) { meta.ext_data.try(&.as_h?).try(&.[]?("host_override")).try(&.as_s) }
      host_override_of.call(EventMetadata.find_by(event_id: event_id)).should eq stand_in

      new_host = "another-host@example.com"
      EventsHelper.stub_calendar_write_access(new_host)
      moved_event_id = "evt-superseding-the-override"
      WebMock.stub(:delete, "https://graph.microsoft.com/v1.0/users/dev%40acaprojects.onmicrosoft.com/calendar/events/#{URI.encode_path_segment(event_id)}")
        .to_return(status: 204, body: "")
      WebMock.stub(:post, "https://graph.microsoft.com/v1.0/users/#{URI.encode_path_segment(new_host)}/calendar/events")
        .to_return(body: EventsHelper.mock_event_id(moved_event_id, "ical-superseded", recurring: false, organizer: new_host).to_json)

      SignalSpy.clear
      client.patch("#{EVENTS_BASE}/#{event_id}?system_id=#{system_id}", headers: headers,
        body: EventsHelper.reassign_host_input(host: new_host)).status_code.should eq(200)
      sleep 100.milliseconds

      # the new host owns the meeting, so nothing is left standing in for them
      moved = EventMetadata.find_by(event_id: moved_event_id)
      moved.host_email.should eq new_host
      host_override_of.call(moved).should be_nil

      # and the person who was actually hosting is the one told they no longer are
      payload = SignalSpy.received(changed).last.payload
      payload["host"].as_s.should eq new_host
      payload["previous_host_email"].as_s.should eq stand_in
    end

    it "does not move the meeting when the host field repeats the organiser" do
      event_id, _ = create_event.call(false)

      WebMock.stub(:delete, "https://graph.microsoft.com/v1.0/users/dev%40acaprojects.onmicrosoft.com/calendar/events/#{URI.encode_path_segment(event_id)}")
        .to_return { raise "the meeting must not be cancelled" }

      client.patch("#{EVENTS_BASE}/#{event_id}?system_id=#{system_id}", headers: headers,
        body: EventsHelper.reassign_host_input(host: organiser)).status_code.should eq(200)
      sleep 100.milliseconds

      payload = SignalSpy.received(changed).last.payload
      payload["host"].as_s.should eq organiser
      payload["previous_host_email"].as_s.should eq organiser
    end

    it "refuses to move a recurring meeting rather than mangling the series" do
      WebMock.reset
      EventsHelper.stub_event_tokens
      EventsHelper.stub_update_endpoints

      created = JSON.parse(client.post(EVENTS_BASE, headers: headers, body: EventsHelper.create_recurring_event_input).body).as_h
      recurring_id = created["id"].to_s
      EventsHelper.stub_room_event_query(recurring_id)

      new_host = "another-host@example.com"
      EventsHelper.stub_calendar_write_access(new_host)
      WebMock.stub(:delete, "https://graph.microsoft.com/v1.0/users/dev%40acaprojects.onmicrosoft.com/calendar/events/#{URI.encode_path_segment(recurring_id)}")
        .to_return { raise "the series must not be cancelled" }

      resp = client.patch("#{EVENTS_BASE}/#{recurring_id}?system_id=#{system_id}", headers: headers,
        body: EventsHelper.reassign_host_input(host: new_host))
      resp.status_code.should eq(400)
      resp.body.should contain "recurring"
    end

    it "ignores a host field that has fallen back to the requesting user" do
      event_id, _ = create_event.call(false)

      # an attendee edits the meeting; front ends fall back to the current user
      # when they cannot resolve the organiser, which must not steal the event
      attendee_headers = Mock::Headers.office365_normal_user(requester)
      client.patch("#{EVENTS_BASE}/#{event_id}?system_id=#{system_id}", headers: attendee_headers,
        body: EventsHelper.reassign_host_input(host: requester)).status_code.should eq(200)
      sleep 100.milliseconds

      payload = SignalSpy.received(changed).last.payload
      payload["host"].as_s.should eq organiser
      payload["previous_host_email"].as_s.should eq organiser
    end

    it "clears the reassignment when the override is emptied" do
      event_id, _ = create_event.call(false)

      new_host = "temporary-host@example.com"
      client.patch("#{EVENTS_BASE}/#{event_id}?system_id=#{system_id}", headers: headers,
        body: EventsHelper.reassign_host_input(host_override: new_host)).status_code.should eq(200)
      sleep 100.milliseconds

      SignalSpy.clear
      client.patch("#{EVENTS_BASE}/#{event_id}?system_id=#{system_id}", headers: headers,
        body: EventsHelper.reassign_host_input(host_override: "")).status_code.should eq(200)
      sleep 100.milliseconds

      payload = SignalSpy.received(changed).last.payload
      payload["host"].as_s.should eq organiser
      payload["previous_host_email"].as_s.should eq new_host
    end

    it "keeps the reassignment, and does not re-invite anyone, when the event changes room" do
      event_id, _ = create_event.call(false)

      new_host = "moved-host@example.com"
      client.patch("#{EVENTS_BASE}/#{event_id}?system_id=#{system_id}", headers: headers,
        body: EventsHelper.reassign_host_input(host_override: new_host, attendee: requester)).status_code.should eq(200)
      sleep 100.milliseconds

      # the room the event moves to
      SystemsHelper.load_fixture("systems.json")
      moved_system_id = "sys_id"

      SignalSpy.clear
      client.patch("#{EVENTS_BASE}/#{event_id}?system_id=#{system_id}", headers: headers,
        body: EventsHelper.reassign_host_input(host_override: new_host, attendee: requester, system_id: moved_system_id)).status_code.should eq(200)
      sleep 100.milliseconds

      payload = SignalSpy.received(changed).last.payload
      payload["previous_system_id"].as_s.should eq system_id
      payload["system_id"].as_s.should eq moved_system_id
      # a move must not read as a reassignment back to the organiser
      payload["host"].as_s.should eq new_host
      payload["previous_host_email"].as_s.should eq new_host

      # the visitor was already attending — the move is a change, not an invite
      SignalSpy.payloads(attending).map(&.["attendee_email"].as_s).should_not contain requester
    end

    it "puts the new host in the meeting so it reaches their calendar" do
      event_id, patch_bodies = create_event.call(false)

      new_host = "not-invited@example.com"
      client.patch("#{EVENTS_BASE}/#{event_id}?system_id=#{system_id}", headers: headers,
        body: EventsHelper.reassign_host_input(host_override: new_host)).status_code.should eq(200)

      # Office365 cannot move the organiser, but the new host must at least be
      # in the meeting for it to show up in their calendar
      invited = JSON.parse(patch_bodies.first)["attendees"].as_a.map { |attendee| attendee["emailAddress"]["address"].as_s.downcase }
      invited.should contain new_host
    end

    it "drops a reassignment when the calendar reports a different organiser" do
      event_id, _ = create_event.call(false)

      new_host = "placeos-host@example.com"
      client.patch("#{EVENTS_BASE}/#{event_id}?system_id=#{system_id}", headers: headers,
        body: EventsHelper.reassign_host_input(host_override: new_host)).status_code.should eq(200)
      sleep 100.milliseconds
      SignalSpy.received(changed).last.payload["host"].as_s.should eq new_host

      # Office365 owns the organiser, so a change there wins: recreating the
      # meeting under someone else must not leave the old reassignment in place
      SignalSpy.clear
      outlook_organiser = "outlook-organiser@example.com"
      meta = EventMetadata.find_by(event_id: event_id)

      client.post("#{EVENTS_BASE}/notify/updated/#{system_id}/#{event_id}", headers: headers, body: %({
        "event_start": #{meta.event_start},
        "event_end": #{meta.event_end},
        "id": "#{event_id}",
        "host": "#{outlook_organiser}",
        "ical_uid": "#{meta.ical_uid}",
        "attendees": [],
        "private": false,
        "all_day": false
      })).status_code.should eq(202)
      sleep 100.milliseconds

      payload = SignalSpy.received(changed).last.payload
      payload["host"].as_s.should eq outlook_organiser
      payload["organiser_email"].as_s.should eq outlook_organiser
      # the person who was hosting is told they no longer are
      payload["previous_host_email"].as_s.should eq new_host
      EventMetadata.find_by(event_id: event_id).ext_data.not_nil!.as_h.has_key?("host_override").should be_false
    end

    it "announces new visitors as attending the reassigned host" do
      event_id, _ = create_event.call(false)

      new_host = "new-host@example.com"
      client.patch("#{EVENTS_BASE}/#{event_id}?system_id=#{system_id}", headers: headers,
        body: EventsHelper.reassign_host_input(host_override: new_host, extra_attendee: "guest@external.com")).status_code.should eq(200)
      sleep 100.milliseconds

      # the visitor mailer skips emailing the host their own invite, which only
      # works when the reassignment is reflected here too
      guest = SignalSpy.received(attending, &.["attendee_email"].==("guest@external.com")).first?
      guest.should_not be_nil
      guest.not_nil!.payload["host"].as_s.should eq new_host
    end
  end

  # Metadata is stored per room, so an event that changes room used to start a
  # fresh record and re-announce every visitor as newly invited (PPT-2375).
  describe "room moves", tags: "PPT-2375" do
    it "keeps the meeting's metadata and does not re-invite anyone" do
      WebMock.reset
      EventsHelper.stub_event_tokens
      EventsHelper.stub_update_endpoints

      system_id = "sys-rJQQlR4Cn7"
      created = JSON.parse(client.post(EVENTS_BASE, headers: headers, body: EventsHelper.create_event_input).body).as_h
      event_id = created["id"].to_s
      EventsHelper.stub_room_event_query(event_id)

      # the room the event moves to
      SystemsHelper.load_fixture("systems.json")
      moved_system_id = "sys_id"

      before = EventMetadata.find_by(event_id: event_id)
      before.system_id.should eq system_id
      sleep 100.milliseconds # the create's signals are not part of the example
      SignalSpy.clear

      # the same guest list as the meeting was created with, moved to another room
      body = EventsHelper.create_event_input.gsub(%("system_id": "#{system_id}"), %("system_id": "#{moved_system_id}"))
      client.patch("#{EVENTS_BASE}/#{event_id}?system_id=#{system_id}", headers: headers, body: body).status_code.should eq(200)
      sleep 100.milliseconds

      # the same record, now against the new room, so the visitors and their
      # check-in state come with it
      after = EventMetadata.find!(before.id.not_nil!)
      after.system_id.should eq moved_system_id
      after.resource_calendar.should eq "room2@example.com"
      after.attendees.to_a.size.should eq before.attendees.to_a.size

      # the move is a change, not an invitation
      payload = SignalSpy.received("placeos/staff/event/changed").last.payload
      payload["previous_system_id"].as_s.should eq system_id
      payload["system_id"].as_s.should eq moved_system_id
      SignalSpy.payloads("placeos/staff/guest/attending").map(&.["attendee_email"].as_s).should_not contain "jon@example.com"
    end
  end
end
