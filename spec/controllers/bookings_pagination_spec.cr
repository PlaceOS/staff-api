require "../spec_helper"
require "./helpers/booking_helper"
require "./helpers/guest_helper"

# the route and query params of a response's `Link: rel="next"` header, nil on the last page
private def pager_next_link(result) : {String, Hash(String, String)}?
  link = result.headers["Link"]? || return
  route = URI.decode(link.split(">;")[0][1..])
  {route, URI.parse(route).query_params.to_h}
end

# a page of results: the `{id, instance}` pairs returned and the response, for header checks
private record PagerPage, rows : Array({Int64, Int64?}), result : HTTP::Client::Response

# follows `Link: rel="next"` until the last page, failing if a link repeats its request
private def pager_follow(client, route : String, headers) : Array(PagerPage)
  pages = [] of PagerPage
  next_route = route

  50.times do
    result = client.get(next_route, headers: headers)
    result.status_code.should eq 200

    rows = JSON.parse(result.body).as_a.map do |booking|
      {booking["id"].as_i64, booking["instance"]?.try(&.as_i64?)}
    end
    pages << PagerPage.new(rows, result)

    link = pager_next_link(result)
    return pages unless link

    link[1].should_not eq(URI.parse(next_route).query_params.to_h)
    next_route = link[0]
  end

  raise "pagination did not terminate within 50 pages"
end

private def pager_ids(pages : Array(PagerPage)) : Array(Int64)
  pages.flat_map(&.rows.map(&.[0]))
end

describe Bookings do
  Spec.before_each do
    Booking.clear
    Attendee.truncate
    Guest.truncate
  end

  client = AC::SpecHelper.client
  headers = Mock::Headers.office365_guest

  describe "#index cursor pagination" do
    zone = "zone-cursor-pager"

    # bookings in `zone` overlapping the next 90 minutes, all sharing one `created`
    # second so the page boundaries fall inside a `created` tie
    make_bookings = ->(count : Int32) do
      tenant_id = get_tenant.id.not_nil!
      bookings = Array(Booking).new(count) do
        BookingsHelper.create_booking(tenant_id, Faker::Internet.email, zones: [zone])
      end
      PgORM::Database.exec_sql(
        "UPDATE bookings SET created = $1 WHERE tenant_id = $2 AND $3 = ANY (zones)",
        Time.utc.to_unix, tenant_id, zone
      )
      bookings
    end

    route_for = ->(limit : Int32) do
      starting = Time.utc.to_unix
      ending = 90.minutes.from_now.to_unix
      "#{BOOKINGS_BASE}/?period_start=#{starting}&period_end=#{ending}&type=desk&zones=#{zone}&limit=#{limit}"
    end

    it "should link to the next page with a cursor instead of an offset" do
      make_bookings.call(5)

      result = client.get(route_for.call(2), headers: headers)
      result.status_code.should eq 200
      JSON.parse(result.body).as_a.size.should eq 2
      result.headers["X-Total-Count"].should eq "5"
      result.headers["Content-Range"].should eq "bookings 0-1/5"

      _route, params = pager_next_link(result).not_nil!
      params["cursor"]?.should_not be_nil
      params.has_key?("offset").should be_false
      params["limit"].should eq "2"
    end

    it "should return every booking exactly once, in the unpaged order, when following cursor links" do
      bookings = make_bookings.call(7)

      unpaged = JSON.parse(client.get(route_for.call(100), headers: headers).body).as_a.map(&.["id"].as_i64)
      unpaged.size.should eq 7
      unpaged.to_set.should eq bookings.map(&.id.not_nil!).to_set

      pages = pager_follow(client, route_for.call(2), headers)
      pages.size.should eq 4
      pager_ids(pages).should eq unpaged
    end

    it "should not count or send a total on cursor pages" do
      make_bookings.call(5)

      pages = pager_follow(client, route_for.call(2), headers)
      pages.size.should eq 3

      pages.first.result.headers["X-Total-Count"].should eq "5"
      pages[1..].each do |page|
        page.result.headers["X-Total-Count"]?.should be_nil
        page.result.headers["Content-Range"]?.should be_nil
      end
    end

    it "should still accept a legacy offset and link onwards with a cursor" do
      make_bookings.call(5)
      unpaged = JSON.parse(client.get(route_for.call(100), headers: headers).body).as_a.map(&.["id"].as_i64)

      result = client.get("#{route_for.call(2)}&offset=2", headers: headers)
      result.status_code.should eq 200
      JSON.parse(result.body).as_a.map(&.["id"].as_i64).should eq unpaged[2, 2]

      next_route, params = pager_next_link(result).not_nil!
      params["cursor"]?.should_not be_nil
      params.has_key?("offset").should be_false

      last = client.get(next_route, headers: headers)
      JSON.parse(last.body).as_a.map(&.["id"].as_i64).should eq unpaged[4, 1]
      pager_next_link(last).should be_nil
    end

    it "should ignore offset when a cursor is also given" do
      make_bookings.call(5)

      first = client.get(route_for.call(2), headers: headers)
      next_route, _params = pager_next_link(first).not_nil!

      expected = JSON.parse(client.get(next_route, headers: headers).body).as_a.map(&.["id"].as_i64)
      with_offset = JSON.parse(client.get("#{next_route}&offset=4", headers: headers).body).as_a.map(&.["id"].as_i64)
      with_offset.should eq expected
    end

    it "should reject an invalid cursor" do
      make_bookings.call(1)

      result = client.get("#{route_for.call(2)}&cursor=not-a-cursor", headers: headers)
      result.status_code.should eq 400
    end

    it "should handle limits that cannot use a lookahead row" do
      bookings = make_bookings.call(2)

      {0, -1, Int32::MAX}.each do |limit|
        result = client.get(route_for.call(limit), headers: headers)
        result.status_code.should eq 200
        JSON.parse(result.body).as_a.size.should eq(limit.zero? ? 0 : bookings.size)
        pager_next_link(result).should be_nil
      end
    end

    it "should include the joined guests, with the attendee check in state, on every page" do
      bookings = make_bookings.call(3)
      tenant_id = get_tenant.id.not_nil!
      guest_emails = bookings.to_h do |booking|
        guest = GuestsHelper.create_guest(tenant_id)
        Attendee.create!(
          booking_id: booking.id.not_nil!,
          guest_id: guest.id,
          tenant_id: tenant_id,
          checked_in: true,
          visit_expected: true,
        )
        {booking.id.not_nil!, guest.email}
      end

      next_route = route_for.call(1)
      seen = 0
      while next_route
        result = client.get(next_route, headers: headers)
        result.status_code.should eq 200
        # the list renders the joined guests (with the attendee's checked_in), not attendees
        JSON.parse(result.body).as_a.each do |booking|
          guests = booking["guests"].as_a
          guests.size.should eq 1
          guests.first["email"].as_s.should eq guest_emails[booking["id"].as_i64]
          guests.first["checked_in"].as_bool.should be_true
          seen += 1
        end
        next_route = pager_next_link(result).try(&.[0])
      end
      seen.should eq 3
    end
  end

  describe "#index cursor pagination with recurring bookings" do
    zone = "zone-cursor-recurring"
    day_start = Time.local.at_beginning_of_day
    starting = day_start.to_unix
    ending = (day_start + 4.5.days).to_unix

    # a daily recurring booking with 5 occurrences in the queried period
    make_recurring = ->(tenant_id : Int64) do
      booking = BookingsHelper.create_booking(tenant_id, Faker::Internet.email, zones: [zone])
      booking.recurrence_type = :daily
      booking.recurrence_days = 0b1111111
      booking.timezone = "Europe/Berlin"
      booking.booking_start = (day_start + 4.hours).to_unix
      booking.booking_end = (day_start + 6.hours).to_unix
      booking.save!
      booking
    end

    make_standard = ->(tenant_id : Int64) do
      BookingsHelper.create_booking(tenant_id, Faker::Internet.email, [zone], (day_start + 2.hours).to_unix, (day_start + 3.hours).to_unix)
    end

    route = "#{BOOKINGS_BASE}/?period_start=#{starting}&period_end=#{ending}&type=desk&zones=#{zone}&limit=2"

    it "should return standard bookings first, then every recurring instance once, using cursor links" do
      tenant_id = get_tenant.id.not_nil!
      series = Array(Booking).new(2) { make_recurring.call(tenant_id) }
      standard = Array(Booking).new(3) { make_standard.call(tenant_id) }

      pages = pager_follow(client, route, headers)
      pages[0..-2].each do |page|
        _route, params = pager_next_link(page.result).not_nil!
        params.has_key?("offset").should be_false
      end
      # the series is part consumed across page breaks, so later links carry a recurrence index
      pages.any? { |page| pager_next_link(page.result).try(&.[1]["recurrence"]?.try(&.!=("0"))) }.should be_true

      rows = pages.flat_map(&.rows)
      rows[0, 3].map(&.[0]).to_set.should eq standard.map(&.id.not_nil!).to_set
      rows[0, 3].all? { |row| row[1].nil? }.should be_true

      expected = series.flat_map do |booking|
        booking.calculate_daily(Time.unix(starting), Time.unix(ending)).instances.map { |time| {booking.id.not_nil!, time.to_unix.as(Int64?)} }
      end
      expected.size.should eq 10
      rows[3..].size.should eq expected.size
      rows[3..].to_set.should eq expected.to_set
    end

    it "should page through deleted standard and recurring bookings with include_deleted" do
      tenant_id = get_tenant.id.not_nil!

      active = make_recurring.call(tenant_id)
      deleted_series = make_recurring.call(tenant_id)
      deleted_series.deleted = true
      deleted_series.deleted_at = Time.utc.to_unix
      deleted_series.save!

      standard = make_standard.call(tenant_id)
      deleted_standard = make_standard.call(tenant_id)
      deleted_standard.deleted = true
      deleted_standard.deleted_at = Time.utc.to_unix
      deleted_standard.save!

      pages = pager_follow(client, "#{route}&include_deleted=true", headers)
      rows = pages.flat_map(&.rows)

      instances = ->(booking : Booking) do
        booking.calculate_daily(Time.unix(starting), Time.unix(ending)).instances.map { |time| {booking.id.not_nil!, time.to_unix.as(Int64?)} }
      end
      expected = instances.call(active) + instances.call(deleted_series)
      expected << {standard.id.not_nil!, nil.as(Int64?)}
      expected << {deleted_standard.id.not_nil!, nil.as(Int64?)}

      rows.size.should eq expected.size
      rows.to_set.should eq expected.to_set
    end

    it "should continue through a recurring series using the links from /booked" do
      tenant_id = get_tenant.id.not_nil!
      standard = make_standard.call(tenant_id)
      series = make_recurring.call(tenant_id)
      booked_route = "#{BOOKINGS_BASE}/booked?period_start=#{starting}&period_end=#{ending}&type=desk&zones=#{zone}&limit=1"

      result = client.get(booked_route, headers: headers)
      result.status_code.should eq 200
      JSON.parse(result.body).as_a.map(&.as_s).should eq standard.asset_ids

      5.times do |index|
        next_route, params = pager_next_link(result).not_nil!
        params["cursor"]?.should_not be_nil
        (params["recurrence"]? || "0").should eq index.to_s

        result = client.get(next_route, headers: headers)
        result.status_code.should eq 200
        JSON.parse(result.body).as_a.map(&.as_s).should eq series.asset_ids
      end
      pager_next_link(result).should be_nil
    end
  end
end
