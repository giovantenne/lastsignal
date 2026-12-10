# frozen_string_literal: true

class EmergencyController < ApplicationController
  # Public endpoint - no authentication required
  # This controller uses the public layout by default

  include SecurityNotices

  layout "public"
  before_action :require_form_submission, only: :confirm
  after_action :prevent_emergency_caching

  # GET /emergency
  # Shows the emergency stop form
  def show
  end

  # POST /emergency
  # Validates email + recovery code and stops delivery
  def confirm
    email = @email = form_value(:email)&.downcase&.strip
    recovery_code = form_value(:recovery_code)

    if email.blank? || recovery_code.blank?
      flash.now[:alert] = "Please enter both your email address and recovery code."
      return render :show, status: :unprocessable_entity
    end

    user = User.find_by(email: email)

    # Constant-time failure to prevent user enumeration
    unless user
      normalized = recovery_code.to_s.gsub("-", "").upcase
      digest = Digest::SHA256.hexdigest(normalized)
      ActiveSupport::SecurityUtils.secure_compare(digest, "0" * 64)
      flash.now[:alert] = "Invalid email or recovery code."
      return render :show, status: :unprocessable_entity
    end

    # Checks the code and the state, pauses and replaces the code as one
    # step, and leaves `user` as the account is stored.
    new_recovery_code = user.use_recovery_code!(recovery_code)

    # Nothing is left to stop once messages are delivered, even if that was
    # decided while this request was on its way. Say so, and leave the code
    # as it is: it is what resets or deletes the account.
    if new_recovery_code.nil? && user.delivered? && user.verify_recovery_code(recovery_code)
      flash.now[:alert] = "Your messages have already been delivered, so there is nothing left to stop. " \
        "To revoke the delivery links, sign in and reset or delete your account from the dashboard, " \
        "with this same recovery code."
      return render :show, status: :unprocessable_entity
    end

    if new_recovery_code
      # Log the emergency stop
      AuditLog.log(
        action: "emergency_stop",
        user: user,
        actor_type: "user",
        request: request,
        metadata: { state_before: user.state_before_emergency_stop }
      )
      send_security_notice([ { kind: "emergency_stop" } ], user: user)

      render :success
    else
      # Only possible for an existing account; the response stays the same.
      AuditLog.log(
        action: "recovery_code_invalid",
        user: user,
        actor_type: "user",
        request: request,
        metadata: { attempted_action: "emergency_stop" }
      )

      flash.now[:alert] = "Invalid email or recovery code."
      render :show, status: :unprocessable_entity
    end
  end

  private

  def prevent_emergency_caching
    set_no_store_cache_headers
  end
end
