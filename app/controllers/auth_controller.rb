# frozen_string_literal: true

class AuthController < ApplicationController
  before_action :require_form_submission, only: :create
  before_action :redirect_if_authenticated, only: [ :new, :create, :verify, :complete ]
  after_action :prevent_magic_link_caching, only: [ :verify, :complete ]

  # GET /auth/login
  def new
  end

  # POST /auth/magic_link
  def create
    email = form_value(:email)&.downcase&.strip

    if email.present? && email.length <= AppConfig.email_max_length && email.match?(URI::MailTo::EMAIL_REGEXP)
      unless AppConfig.allowlisted_email?(email)
        flash[:alert] = "This instance is private. Your email isn't authorized."
        return redirect_to login_path
      end

      # Find or create user
      user = User.find_or_create_by!(email: email)

      # Generate magic link token
      token_record, raw_token = MagicLinkToken.generate_for(user, request: request)

      # Send magic link email
      AuthMailer.magic_link(user, raw_token).deliver_later

      AuditLog.log(
        action: "login_requested",
        user: user,
        metadata: {},
        request: request
      )

      AuditLog.log(
        action: "magic_link_sent",
        user: user,
        actor_type: "system",
        metadata: {},
        request: request
      )

      flash[:notice] = "Check your email for a login link. It expires in #{AppConfig.magic_link_ttl_minutes} minutes."
    else
      flash[:alert] = "Please enter a valid email address."
    end

    redirect_to login_path
  end

  # GET /auth/verify/:token
  #
  # Only asks to go on. Mail scanners open the links in an email by
  # themselves, and signing in counts as a check-in: if opening the link were
  # enough, a scanner could keep the switch from firing with nobody there.
  def verify
    @raw_token = params[:token]
    token = MagicLinkToken.find_and_verify(@raw_token)
    return refuse_magic_link unless token

    @user = token.user
  end

  # POST /auth/verify/:token
  def complete
    token = MagicLinkToken.consume(params[:token])

    if token
      unless AppConfig.allowlisted_email?(token.user.email)
        flash[:alert] = "This instance is private. Your email isn't authorized."
        return redirect_to login_path
      end

      # Prevent session fixation: invalidate old session before authenticating
      reset_session

      # Create session
      session[:user_id] = token.user_id
      session[:created_at] = Time.current.to_i
      @current_user = token.user

      # Treat login as a check-in
      token.user.confirm_checkin!

      AuditLog.log(
        action: "login_success",
        user: token.user,
        metadata: {},
        request: request
      )

      # A user who has not saved their recovery code yet gets a new one. Not
      # once the account is delivered: from then on the code is what stands
      # between someone who can read the mailbox and resetting or deleting the
      # account, so signing in must not hand one out.
      if !token.user.delivered? && !token.user.recovery_code_viewed?
        render_recovery_code_dashboard(token.user, token.user.generate_recovery_code!)
      else
        flash[:notice] = "You're now signed in."
        redirect_to dashboard_path
      end
    else
      refuse_magic_link
    end
  end

  # DELETE /auth/logout
  def destroy
    user = current_user

    session.delete(:user_id)
    session.delete(:created_at)

    AuditLog.log(
      action: "logout",
      user: user,
      metadata: {},
      request: request
    ) if user

    flash[:notice] = "You have been signed out."
    redirect_to login_path
  end

  private

  def refuse_magic_link
    flash[:alert] = "Invalid or expired login link. Please request a new one."
    redirect_to login_path
  end

  def render_recovery_code_dashboard(user, recovery_code)
    @user = user
    @recipients_count = user.recipients.accepted.count
    @messages_count = user.messages.count
    @has_active_messages = user.has_active_messages?
    @outdated_key_count = user.recipients.with_outdated_key.count
    @show_recovery_code = recovery_code

    flash.now[:notice] = "Recovery code generated. Save it in a safe place."
    render "dashboard/show", status: :ok
  end

  def prevent_magic_link_caching
    set_no_store_cache_headers
  end
end
