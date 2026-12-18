require "redis-cluster"

# Helpers for interacting with PlaceOS resources
module Utils::PlaceOSHelpers
  Log = ::App::Log.for("calendar")

  # The authority (PlaceOS domain) this request is being made against
  getter current_authority : PlaceOS::Model::Authority? { PlaceOS::Model::Authority.find_by_domain(request.hostname.as(String)) }

  # Loads a level map (a zone's `map_id`), a relative url is a PlaceOS upload on the
  # authority's domain, loaded with this request's credentials
  def level_map(url : String) : StaffApi::LevelMap
    StaffApi::LevelMap.load(url, upload_origin, map_credentials)
  end

  # Fetches a file PlaceOS links to, such as an image, see `level_map`
  def fetch_upload(url : String, accept : String, max_bytes : Int32, label : String) : StaffApi::Upload::File
    StaffApi::Upload.fetch(url, upload_origin, map_credentials, accept: accept, max_bytes: max_bytes, label: label)
  end

  # the largest file relayed to a card, MCP hosts send it in a single message
  MAX_CARD_FILE_BYTES = 5 * 1024 * 1024

  # Responds with the level map SVG and where the element is on it, in the `X-Map-Pin`
  # (x,y), `X-Map-View-Box` and `X-Map-Level` headers, with `X-Map-Location` naming the
  # level and its building (URI encoded, "Level 1 · Sydney"). 404 when it isn't drawn on the map
  def render_level_map(level : PlaceOS::Model::Zone, element_id : String) : Nil
    url = level.map_id.presence
    raise Error::NotFound.new("level #{level.id} doesn't have a map") unless url
    map = level_map(url)
    pin = map.centers[element_id]?
    raise Error::NotFound.new("#{element_id} isn't drawn on the level map") unless pin

    @__render_called__ = true
    response.headers["X-Map-Level"] = level.id.as(String)
    response.headers["X-Map-Location"] = URI.encode_path_segment(map_location(level))
    response.headers["X-Map-Pin"] = "#{pin.x},#{pin.y}"
    map.view_box.try { |box| response.headers["X-Map-View-Box"] = box }
    svg = map.svg
    if svg.bytesize > MAX_CARD_FILE_BYTES
      response.status = :payload_too_large
      response.content_type = "text/plain"
      response.print "the level map is too large to return (#{svg.bytesize} bytes)"
    else
      response.content_type = "image/svg+xml"
      response.print svg
    end
  end

  # "Level 1 · Sydney": the level's name and its parent's, i.e. the building
  private def map_location(level : PlaceOS::Model::Zone) : String
    parent = level.parent_id.presence.try { |id| PlaceOS::Model::Zone.find?(id) }
    [level, parent].compact.map { |zone| zone.display_name.presence || zone.name }.join(" · ")
  end

  private def upload_origin : URI
    URI.parse("https://#{current_authority.as(PlaceOS::Model::Authority).domain}")
  end

  private def map_credentials : HTTP::Headers
    headers = HTTP::Headers.new
    if api_key = request.headers["X-API-Key"]? || params["api-key"]? || cookies["api-key"]?.try(&.value)
      headers["X-API-Key"] = api_key
    elsif token = acquire_token
      headers["Authorization"] = "Bearer #{token}"
    end
    headers
  end

  # Systems
  # =======

  # Guests can only access the systems they've been invited to.
  # Some routes allow unauthenticated requests (i.e. adding an attendee to a public event)
  def find_system!(id : String) : PlaceOS::Model::ControlSystem
    if auth_token_present? && user_token.guest_scope? && !user_token.user.roles.includes?(id)
      raise Error::Forbidden.new("guest #{user_token.id} cannot access system #{id}")
    end
    PlaceOS::Model::ControlSystem.find!(id)
  end

  def systems_with_emails(emails : Enumerable(String)) : Array(PlaceOS::Model::ControlSystem)
    emails = emails.map(&.strip.downcase).uniq!
    return [] of PlaceOS::Model::ControlSystem if emails.empty?
    PlaceOS::Model::ControlSystem.where(email: emails).to_a
  end

  # Signals
  # =======

  @@redis : Redis::Client? = nil
  @@redis_lock = Mutex.new

  protected def self.with_redis(&)
    @@redis_lock.synchronize do
      redis = @@redis ||= Redis::Client.boot(App::REDIS_URL)
      yield redis
    end
  end

  # Raises when redis can't be reached, used by the health check
  def self.redis_ping : String
    with_redis(&.ping).to_s
  end

  # Publishes JSON data to drivers and frontends listening on the channel,
  # both globally and scoped to this domain's authority.
  # A failed signal is logged and doesn't fail the request.
  def signal(channel : String, payload) : Nil
    data = payload.to_json
    paths = ["placeos/#{channel}"]
    if authority_id = current_authority.try(&.id)
      paths << "placeos/#{authority_id}/#{channel}"
    end

    Utils::PlaceOSHelpers.with_redis do |redis|
      paths.each { |path| redis.publish(path, data) }
    end
  rescue error
    ::App::Log.error(exception: error) { "failed to signal #{channel}" }
  end

  # Azure B2B guests sign in with their home email (e.g. will@place.technology)
  # but Exchange addresses the guest's mailbox by the tenant-local directory
  # object. Delegated Office365 clients authenticate with the user's own token,
  # so the calendar client addresses their own calendar through Graph `/me`
  # (see `client`, which sets `current_user`) without a directory lookup.
  # Non-delegated clients (service accounts) retry with the directory
  # object id when Exchange rejects the home email, using the id instead of the
  # guest UPN because UPNs contain URL-significant `#` characters and are
  # downcased by the calendar client.
  @calendar_account : String? = nil
  @calendar_upn : String? = nil

  record CalendarEventBatch,
    responses : Hash(HTTP::Request, HTTP::Client::Response),
    mappings : Array(Tuple(HTTP::Request, String, PlaceOS::Model::ControlSystem?)),
    account : String

  # Delegated Office365 clients authenticate as the signed-in user, whose own
  # mailbox the calendar client requests through Graph `/me`.
  private def delegated_current_user? : Bool
    client.delegated_access? && client.client_id == :office365
  end

  # true when a request for this mailbox is made through Graph `/me`
  private def current_user_mailbox?(mailbox : String) : Bool
    return false unless auth_token_present?
    mailbox.downcase == user.email.downcase && delegated_current_user?
  end

  # Runs a calendar call as the current user, retrying with the guest's
  # tenant-local directory account when Exchange rejects the home email.
  # `calendar_id` is rewritten too when it is the user's own calendar, leaving
  # room resource calendars untouched.
  def with_calendar_account(user_id : String, calendar_id : String? = nil, &)
    return yield user_id, calendar_id unless auth_token_present?

    email = user.email.downcase
    return yield user_id, calendar_id unless (calendar_id || user_id).downcase == email

    begin
      yield email, rewrite_calendar_id(calendar_id, email, email)
    rescue error : PlaceCalendar::Exception
      raise error unless guest_account_error?(error)

      account = begin
        calendar_account
      rescue ex
        Log.warn(exception: ex) { "failed to resolve calendar account for #{email}" }
        raise error
      end
      raise error if account == email
      yield account, rewrite_calendar_id(calendar_id, email, account)
    end
  end

  private def rewrite_calendar_id(calendar_id : String?, email : String, account : String) : String?
    calendar_id.try { |id| id.downcase == email ? account : id }
  end

  private def calendar_account : String
    email = user.email.downcase
    @calendar_account ||= begin
      resolved = client.get_user_by_email(email)
      # calendar requests are made as this account, so it must be the caller's own
      if resolved && {resolved.email, resolved.username}.none? { |address| address.try(&.downcase) == email }
        Log.warn { "directory lookup for #{email} returned a different user (#{resolved.id}), ignoring it" }
        resolved = nil
      end
      username = resolved.try(&.username).presence.try(&.downcase)
      @calendar_upn = username

      if username && username != email
        resolved.try(&.id).presence || username
      else
        email
      end
    end
  end

  private def guest_account_error?(error : PlaceCalendar::Exception) : Bool
    body = "#{error.http_body} #{error.message}"
    body.includes?("InvalidUserException") ||
      body.includes?("ErrorInvalidUser") ||
      (body.includes?("The requested user") && body.includes?("is invalid"))
  end

  private def guest_response_error?(response : HTTP::Client::Response?) : Bool
    return false unless response
    return false if response.success?
    guest_account_error?(PlaceCalendar::Exception.new(response.status, response.body.to_s))
  end

  # A B2B guest object can exist without an Exchange mailbox in the host tenant.
  # Graph `/me` then returns MailboxNotEnabledForRESTAPI; there are no calendars
  # or events to return, so treat it as an empty calendar rather than a 500.
  private def mailbox_not_enabled_error?(error : PlaceCalendar::Exception) : Bool
    "#{error.http_body} #{error.message}".includes?("MailboxNotEnabledForRESTAPI")
  end

  private def mailbox_not_enabled_response?(response : HTTP::Client::Response?) : Bool
    return false unless response
    return false if response.success?
    response.body.to_s.includes?("MailboxNotEnabledForRESTAPI")
  end

  private def log_mailbox_not_enabled : Nil
    Log.warn { "#{user.email} has no Exchange mailbox in this tenant, returning an empty calendar" }
  end

  def calendar_list_calendars(**options)
    normalize_calendar_ids(calendar_list_calendars_for(user.email, **options))
  end

  def calendar_list_calendars_for(user_id : String, **options)
    with_calendar_account(user_id) do |account, _|
      begin
        client.list_calendars(account, **options)
      rescue error : PlaceCalendar::Exception
        raise error unless current_user_mailbox?(account) && mailbox_not_enabled_error?(error)
        log_mailbox_not_enabled
        [] of PlaceCalendar::Calendar
      end
    end
  end

  def calendar_list_events(user_id : String, calendar_id : String? = nil, period_start : Time = Time.local.at_beginning_of_day, period_end : Time? = nil, **options)
    with_calendar_account(user_id, calendar_id) do |account, cal_id|
      begin
        client.list_events(account, cal_id, period_start, period_end, **options)
      rescue error : PlaceCalendar::Exception
        raise error unless current_user_mailbox?(cal_id || account) && mailbox_not_enabled_error?(error)
        log_mailbox_not_enabled
        [] of PlaceCalendar::Event
      end
    end
  end

  def calendar_get_event(user_id : String, id : String, calendar_id : String? = nil, **options)
    with_calendar_account(user_id, calendar_id) do |account, cal_id|
      client.get_event(account, **options, id: id, calendar_id: cal_id)
    end
  end

  def calendar_create_event(user_id : String, event : PlaceCalendar::Event, calendar_id : String? = nil, **options)
    with_calendar_account(user_id, calendar_id) do |account, cal_id|
      client.create_event(**options, user_id: account, event: event, calendar_id: cal_id)
    end
  end

  def calendar_update_event(user_id : String, event : PlaceCalendar::Event, calendar_id : String? = nil, **options)
    with_calendar_account(user_id, calendar_id) do |account, cal_id|
      client.update_event(**options, user_id: account, event: event, calendar_id: cal_id)
    end
  end

  def calendar_delete_event(user_id : String, id : String, calendar_id : String? = nil, **options)
    with_calendar_account(user_id, calendar_id) do |account, cal_id|
      client.delete_event(**options, user_id: account, id: id, calendar_id: cal_id)
    end
  end

  def calendar_accept_event(user_id : String, id : String, calendar_id : String? = nil, **options)
    with_calendar_account(user_id, calendar_id) do |account, cal_id|
      client.accept_event(account, **options, id: id, calendar_id: cal_id)
    end
  end

  def calendar_decline_event(user_id : String, id : String, calendar_id : String? = nil, **options)
    with_calendar_account(user_id, calendar_id) do |account, cal_id|
      client.decline_event(account, **options, id: id, calendar_id: cal_id)
    end
  end

  def calendar_get_availability(calendars : Array(String), starting : Time, ending : Time, **options)
    email = user.email.downcase
    with_calendar_account(email) do |account, _|
      # the request is made as the guest's directory object, but free/busy
      # schedules are addressed by SMTP address: the guest's UPN
      schedule_id = account == email ? email : (@calendar_upn || account).downcase
      requested = calendars.map { |calendar| calendar.downcase == email ? schedule_id : calendar }
      schedules = client.get_availability(tenant.which_account(account), requested, starting, ending, **options)
      unless schedule_id == email
        schedules.each do |schedule|
          schedule.calendar = email if schedule.calendar.downcase == schedule_id
        end
      end
      schedules
    end
  end

  def calendar_event_batch(
    calendars : Hash(String, PlaceOS::Model::ControlSystem?),
    period_start : Time,
    period_end : Time,
    ical_uid : String? = nil,
    show_deleted : Bool = false,
    filter : String? = nil,
  ) : CalendarEventBatch
    email = user.email.downcase
    built = build_calendar_event_batch(calendars, email, period_start, period_end, ical_uid, show_deleted, filter)
    responses = client.batch(email, built[:requests])

    if delegated_current_user?
      built[:mappings].each do |(request, calendar_id, _)|
        next unless calendar_id.downcase == email
        if mailbox_not_enabled_response?(responses[request]?)
          log_mailbox_not_enabled
          responses[request] = HTTP::Client::Response.new(200, body: %({"value":[]}))
        end
      end
    elsif guest_batch_error?(responses, built[:mappings], email)
      account = begin
        calendar_account
      rescue error
        Log.warn(exception: error) { "failed to resolve calendar account for #{email}" }
        email
      end

      if account != email
        built = build_calendar_event_batch(calendars, account, period_start, period_end, ical_uid, show_deleted, filter)
        responses = client.batch(account, built[:requests])
        return CalendarEventBatch.new(responses, built[:mappings], account)
      end
    end

    CalendarEventBatch.new(responses, built[:mappings], email)
  end

  private def build_calendar_event_batch(
    calendars : Hash(String, PlaceOS::Model::ControlSystem?),
    account : String,
    period_start : Time,
    period_end : Time,
    ical_uid : String?,
    show_deleted : Bool,
    filter : String?,
  ) : NamedTuple(requests: Array(HTTP::Request), mappings: Array(Tuple(HTTP::Request, String, PlaceOS::Model::ControlSystem?)))
    email = user.email.downcase
    requests = [] of HTTP::Request
    mappings = calendars.map do |calendar_id, system|
      own_calendar = calendar_id.downcase == email
      request = client.list_events_request(
        own_calendar ? account : email,
        own_calendar ? account : calendar_id,
        period_start: period_start,
        period_end: period_end,
        showDeleted: show_deleted,
        ical_uid: ical_uid,
        filter: filter,
      )
      Log.debug { "requesting events from: #{request.path}" }
      requests << request
      {request, calendar_id, system}
    end
    {requests: requests, mappings: mappings}
  end

  private def guest_batch_error?(responses, mappings, email : String) : Bool
    mappings.any? do |(request, calendar_id, _)|
      calendar_id.downcase == email && guest_response_error?(responses[request]?)
    end
  end

  private def normalize_calendar_ids(calendars : Array(PlaceCalendar::Calendar)) : Array(PlaceCalendar::Calendar)
    return calendars unless auth_token_present?

    email = user.email.downcase
    account = @calendar_account
    return calendars unless account && account != email

    account = account.downcase
    upn = @calendar_upn
    calendars.each do |calendar|
      calendar_id = calendar.id.try(&.downcase)
      calendar.id = email if calendar_id == account || calendar_id == upn
    end
    calendars
  end

  # The calendars with nothing booked overlapping the period, from one free/busy request
  def free_calendars(calendars : Array(String), starting : Time, ending : Time) : Array(String)
    calendars = calendars.map(&.downcase).uniq!
    return calendars if calendars.empty?

    calendar_get_availability(calendars, starting, ending).each do |status|
      busy = status.availability.any? { |avail| avail.status.busy? && starting < avail.ends_at && ending > avail.starts_at }
      calendars.delete(status.calendar.downcase) if busy
    end
    calendars
  end

  # Get the list of local calendars this user has access to
  def get_user_calendars
    calendar_list_calendars(only_writable: true)
  end

  def matching_calendar_ids(
    calendars : String? = nil,
    zone_ids : String? = nil,
    system_ids : String? = nil,
    features : String? = nil,
    capacity : Int32? = nil,
    bookable : Bool? = nil,
    allow_default = false,
  ) : Hash(String, PlaceOS::Model::ControlSystem?)
    calendars = Set.new(split_list(calendars).map(&.downcase))
    zones = split_list(zone_ids)
    system_ids = split_list(system_ids)

    # Create a map of calendar ids to systems
    system_calendars = {} of String => PlaceOS::Model::ControlSystem?

    # a passed calendar may itself be a room's resource calendar: resolve those against our own
    # system registry so a registered room is recognised without a calendar-provider request
    unless calendars.empty?
      systems_with_emails(calendars).each do |system|
        if calendar = system.email.to_s.downcase.presence
          system_calendars[calendar] = system
          calendars.delete(calendar)
        end
      end
    end

    # existing behaviour for the remaining (non-room) calendars: only obtain events for
    # calendars the user has access to
    unless calendars.empty?
      unless tenant.using_service_account? || tenant.delegated
        calendars &= Set.new(calendar_list_calendars.compact_map(&.id.try &.downcase.presence))
      end
      calendars.each { |calendar| system_calendars[calendar] = nil }
    end

    # Grab systems from zones and individual systems
    systems = zones.empty? ? [] of PlaceOS::Model::ControlSystem : Utils::PlaceOSHelpers.systems_in_zones(zones, split_list(features), capacity, bookable)
    systems.concat system_ids.map { |system_id| find_system!(system_id) }
    systems.each do |system|
      calendar = system.email.to_s.downcase.presence
      system_calendars[calendar] = system if calendar
    end

    # default to the current user if no params were passed
    system_calendars[user.email.downcase] = nil if allow_default && system_calendars.empty? && calendars.empty? && zones.empty? && system_ids.empty?

    system_calendars
  end

  # Systems that are in any of the zones and match all of the filters
  def self.systems_in_zones(zones : Array(String), features : Array(String), capacity : Int32?, bookable : Bool?) : Array(PlaceOS::Model::ControlSystem)
    query = PlaceOS::Model::ControlSystem.where("zones && #{sql_array(zones)}", zones)
    query = query.where("features @> #{sql_array(features)}", features) unless features.empty?
    query = query.where("capacity >= ?", capacity) if capacity
    query = query.where(bookable: bookable) unless bookable.nil?
    query.to_a
  end

  # placeholders for binding an array of values: "ARRAY[?, ?, ...]::text[]"
  protected def self.sql_array(list : Array(String)) : String
    "ARRAY[#{list.join(", ") { "?" }}]::text[]"
  end

  private def split_list(list : String?) : Array(String)
    (list || "").split(',').compact_map(&.strip.presence).uniq!
  end

  enum Permission
    None
    Manage
    Admin
    Deny

    def can_manage?
      manage? || admin?
    end

    def forbidden?
      deny? || none?
    end
  end

  class PermissionsMeta
    include JSON::Serializable

    getter deny : Array(String)?
    getter manage : Array(String)?
    getter admin : Array(String)?

    # Returns {permission_found, access_level}
    def has_access?(groups : Array(String)) : Tuple(Bool, Permission)
      groups.map! &.downcase

      case
      when (is_deny = deny.try(&.map!(&.downcase))) && !(is_deny & groups).empty?
        {false, Permission::Deny}
      when (can_manage = manage.try(&.map!(&.downcase))) && !(can_manage & groups).empty?
        {true, Permission::Manage}
      when (can_admin = admin.try(&.map!(&.downcase))) && !(can_admin & groups).empty?
        {true, Permission::Admin}
      else
        {true, Permission::None}
      end
    end
  end

  # https://docs.google.com/document/d/1OaZljpjLVueFitmFWx8xy8BT8rA2lITyPsIvSYyNNW8/edit#
  # See the section on user-permissions
  def check_access(groups : Array(String), zones : Array(String))
    metadatas = PlaceOS::Model::Metadata.where(
      parent_id: zones,
      name: "permissions"
    ).to_a.to_h { |meta| {meta.parent_id, meta} }

    access = Permission::None
    zones.each do |zone_id|
      if metadata = metadatas[zone_id]?.try(&.details)
        continue, permission = PermissionsMeta.from_json(metadata.to_json).has_access?(groups)
        access = permission unless permission.none?
        break unless continue
      end
    end
    access
  end
end
