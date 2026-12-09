# frozen_string_literal: true

class ApplicationController < ActionController::Base
  # Only allow modern browsers supporting webp images, web push, badges, import maps, CSS nesting, and CSS :has.
  allow_browser versions: :modern

  # Make authentication helpers available in views
  helper_method :current_user, :logged_in?

  after_action :prevent_authenticated_page_caching

  # A session ends this long after the sign-in that opened it, however much it
  # is used. The cookie alone expires only after a week without requests, so
  # a session kept in use (or a copied cookie) would otherwise never end.
  SESSION_MAX_AGE = 30.days

  private

  # Returns the currently logged-in user, or nil if not logged in
  def current_user
    return @current_user if defined?(@current_user)

    user = User.find_by(id: session[:user_id]) if session[:user_id]

    if user && !session_valid_for?(user)
      reset_session
      user = nil
    end

    @current_user = user
  end

  # A session is good for SESSION_MAX_AGE, and not across a delivery: once
  # messages are delivered, a session opened before that is over. Whoever
  # held one has to sign in again, on an account that is by then read-only.
  def session_valid_for?(user)
    signed_in_at = session[:created_at].to_i
    return false if signed_in_at < SESSION_MAX_AGE.ago.to_i
    return false if user.delivered? && user.delivered_at && signed_in_at < user.delivered_at.to_i

    true
  end

  # Returns true if a user is logged in
  def logged_in?
    current_user.present?
  end

  # Before action: require authentication
  def require_authentication
    unless logged_in?
      flash[:alert] = "Please sign in to continue."
      redirect_to login_path
    end
  end

  # Before action: redirect if already logged in
  def redirect_if_authenticated
    if logged_in?
      redirect_to dashboard_path
    end
  end

  def prevent_delivered_actions
    return unless current_user&.delivered?

    message = "Your account is in delivered state and is read-only."

    if request.format.json?
      render json: { error: message }, status: :forbidden
    else
      flash[:alert] = message
      redirect_to dashboard_path
    end
  end

  # For actions that a rate limit counts per submitted value (the email of a
  # login or emergency stop request). The limit reads the value the way a
  # form sends it; Rails would also take it from a JSON body, which the limit
  # does not see, so anything but a form submission is refused.
  def require_form_submission
    head :unsupported_media_type unless request.form_data?
  end

  # A field of the submitted form, and only of the form. `params` would take
  # a field of the same name from the query string first, and the rate limit
  # reads the form: "POST /emergency?email=victim" with another address in
  # the form would act on the victim and be counted under the other address.
  # Anything but text (a list, a nested field, an upload) is no value.
  def form_value(name)
    value = request.request_parameters[name.to_s]
    value if value.is_a?(String)
  end

  def prevent_authenticated_page_caching
    return unless request.format.html?
    return unless logged_in?

    set_no_store_cache_headers
  end

  def set_no_store_cache_headers
    response.cache_control.replace(
      no_store: true,
      no_cache: true,
      private: true,
      must_revalidate: true,
      max_age: 0
    )
    response.headers["Pragma"] = "no-cache"
    response.headers["Expires"] = "0"
  end
end
