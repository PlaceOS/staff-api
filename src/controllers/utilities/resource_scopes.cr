# OAuth scope checks, matching rest-api's semantics: a request needs the `public` scope or the
# controller's own scope (e.g. `events`), with read access for GET requests and write access for
# everything else. `events.read` and `events.write` grant one of these, `events` grants both.
module Utils::ResourceScopes
  Log = ::App::Log.for("scopes")

  alias Access = PlaceOS::Model::UserJWT::Scope::Access

  # the scope named after the controller, i.e. `AssetTypes` -> `asset_types`
  def resource_scope : String
    self.class.name.split("::").last.underscore
  end

  # The default for every route. A POST that only reads should skip this and use `can_read`
  protected def check_jwt_scope
    request.method.in?("GET", "HEAD") ? can_read : can_write
  end

  # For routes visitors can use, which check what the `guest` scope can access themselves
  protected def check_guest_or_jwt_scope
    check_jwt_scope unless user_token.guest_scope?
  end

  protected def can_read
    confirm_scope_access!(Access::Read)
  end

  protected def can_write
    confirm_scope_access!(Access::Write)
  end

  private def confirm_scope_access!(access : Access) : Nil
    # a token may list a resource more than once, i.e. `events.read events.write`
    return if user_token.scope.any? { |scope| scope.resource.in?("public", resource_scope) && scope.access.includes?(access) }

    Log.warn { {message: "#{access} access to #{resource_scope} refused", scope: user_token.scope.join(' '), id: user_token.id} }
    raise Error::Forbidden.new("User does not have #{access} access to #{resource_scope}")
  end
end
