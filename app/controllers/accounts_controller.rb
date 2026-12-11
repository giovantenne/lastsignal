# frozen_string_literal: true

class AccountsController < ApplicationController
  include SecurityNotices

  before_action :require_authentication
  before_action :prevent_delivered_actions, only: [
    :edit,
    :update,
    :regenerate_recovery_code,
    :generate_external_checkin_token,
    :revoke_external_checkin_token
  ]

  # GET /account
  def show
    @user = current_user
    @has_active_messages = current_user.has_active_messages?
    @external_checkin_token = nil
  end

  # GET /account/edit
  def edit
    @user = current_user
    @user.build_trusted_contact if @user.trusted_contact.nil?
  end

  # PATCH/PUT /account
  def update
    @user = current_user
    settings_before = trusted_contact_before = nil
    saved = cycle_restarted = false

    # One lock and one transaction for the save and for what it means for
    # the cycle in progress (User#apply_checkin_setting_changes!). Between the
    # two, the periodic job could deliver on the new settings; and it may
    # have delivered since this request was let in.
    User.transaction do
      @user.lock!
      next if @user.delivered?

      settings_before = checkin_settings
      trusted_contact_before = trusted_contact_settings

      saved = @user.update(account_params)
      raise ActiveRecord::Rollback unless saved

      cycle_restarted = @user.apply_checkin_setting_changes!(
        trusted_contact_removed: trusted_contact_before.present? && trusted_contact_settings.nil?
      )
    end

    return prevent_delivered_actions if @user.delivered? && !saved

    if saved
      changes = log_account_changes(settings_before, trusted_contact_before)
      changes << { kind: "checkin_cycle_restarted" } if cycle_restarted
      send_security_notice(changes)

      if cycle_restarted
        AuditLog.log(
          action: "checkin_confirmed",
          user: @user,
          actor_type: "user",
          metadata: { next_checkin_at: @user.next_checkin_at&.iso8601, source: "account_settings" },
          request: request
        )
        flash[:notice] = "Your settings have been updated. Saving them counted as a check-in: " \
                         "the reminders have stopped and a new check-in cycle has started."
      else
        flash[:notice] = "Your settings have been updated."
      end
      redirect_to account_path
    else
      flash.now[:alert] = "Please correct the errors below."
      render :edit, status: :unprocessable_entity
    end
  end

  # DELETE /account
  # While delivered the account is read-only; deleting it pulls delivered
  # messages from under recipients, so it requires the recovery code.
  def destroy
    @user = current_user

    if @user.delivered? && !@user.verify_recovery_code(params[:recovery_code])
      log_invalid_recovery_code("delete_account")
      flash[:alert] = "Invalid recovery code. Your account was not deleted."
      return redirect_to dashboard_path
    end

    # Wrap in transaction so partial deletion cannot occur.
    # User model has dependent: :destroy on all associations,
    # so @user.destroy! cascades to messages, recipients, tokens, etc.
    ActiveRecord::Base.transaction do
      @user.destroy!
    end

    reset_session

    flash[:notice] = "Your account has been deleted."
    redirect_to login_path
  end

  # POST /account/reset_after_delivery
  # Leaves the delivered state: revokes delivery links and restarts check-ins.
  def reset_after_delivery
    unless current_user.delivered?
      flash[:alert] = "Your account is not in delivered state."
      return redirect_to dashboard_path
    end

    if current_user.reset_after_delivery!(recovery_code: params[:recovery_code])
      CheckinMailer.reset_after_delivery_notice(current_user).deliver_later
      flash[:notice] = "Your account is active again. Delivery links were revoked and a new check-in cycle has started."
    else
      log_invalid_recovery_code("reset_after_delivery")
      flash[:alert] = "Invalid recovery code. Your account was not changed."
    end

    redirect_to dashboard_path
  end

  # POST /account/regenerate_recovery_code
  def regenerate_recovery_code
    new_code = current_user.generate_recovery_code!

    AuditLog.log(
      action: "recovery_code_regenerated",
      user: current_user,
      actor_type: "user",
      request: request
    )
    send_security_notice([ { kind: "recovery_code_regenerated" } ])

    render_recovery_code_dashboard(new_code)
  end

  # POST /account/generate_external_checkin_token
  def generate_external_checkin_token
    new_token = current_user.generate_external_checkin_token!

    AuditLog.log(
      action: "external_checkin_token_generated",
      user: current_user,
      actor_type: "user",
      request: request
    )
    send_security_notice([ { kind: "external_checkin_token_generated" } ])

    @user = current_user
    @has_active_messages = current_user.has_active_messages?
    @external_checkin_token = new_token

    flash.now[:notice] = "External check-in token generated. Copy it now: it won't be shown again."
    render :show, status: :ok
  end

  # DELETE /account/revoke_external_checkin_token
  def revoke_external_checkin_token
    current_user.revoke_external_checkin_token!

    AuditLog.log(
      action: "external_checkin_token_revoked",
      user: current_user,
      actor_type: "user",
      request: request
    )

    send_security_notice([ { kind: "external_checkin_token_revoked" } ])

    flash[:notice] = "External check-in token revoked."
    redirect_to account_path
  end

  private

  # The check-in settings as they take effect, in the units the account
  # page shows. A blank setting means the default, so it is compared by the
  # value it stands for: clearing a field set to the default changes nothing.
  def checkin_settings
    {
      checkin_interval_days: hours_to_days(@user.effective_checkin_interval_hours),
      checkin_attempts: @user.effective_checkin_attempts,
      checkin_attempt_interval_days: hours_to_days(@user.effective_checkin_attempt_interval_hours)
    }
  end

  # Same for the trusted contact, read from the database (nil when there is
  # none). The form sends an empty name as "", the database may hold nil.
  def trusted_contact_settings
    contact = TrustedContact.find_by(user_id: @user.id)
    return nil unless contact

    {
      id: contact.id,
      name: contact.name.presence,
      email: contact.email,
      pause_duration_days: hours_to_days(contact.effective_pause_duration_hours)
    }
  end

  def hours_to_days(hours)
    (hours / 24.0).round
  end

  # Audit entries for what a saved account form actually changed. Returns
  # the changes for the security notice.
  def log_account_changes(settings_before, trusted_contact_before)
    settings_after = checkin_settings
    changed_settings = settings_before.filter_map do |setting, before|
      after = settings_after[setting]
      [ setting, { from: before, to: after } ] unless before == after
    end.to_h

    changes = []

    if changed_settings.any?
      AuditLog.log(
        action: "account_updated",
        user: @user,
        actor_type: "user",
        metadata: changed_settings,
        request: request
      )
      changes << { kind: "checkin_settings_changed", settings: changed_settings }
    end

    trusted_contact_change = log_trusted_contact_change(trusted_contact_before, trusted_contact_settings)
    changes << trusted_contact_change if trusted_contact_change
    changes
  end

  # Only ids and the names of the changed fields: like recipients, the
  # trusted contact's address is not kept in the audit log. Returns the
  # change for the security notice, or nil.
  def log_trusted_contact_change(before, after)
    if before.nil? && after
      action = "trusted_contact_added"
      metadata = { trusted_contact_id: after[:id] }
    elsif before && after.nil?
      action = "trusted_contact_removed"
      metadata = { trusted_contact_id: before[:id] }
    elsif before && after
      changed_fields = %i[name email pause_duration_days].reject { |field| before[field] == after[field] }
      return nil if changed_fields.empty?

      action = "trusted_contact_changed"
      metadata = { trusted_contact_id: after[:id], changed_fields: changed_fields.map(&:to_s) }
      if changed_fields.include?(:pause_duration_days)
        metadata[:pause_duration_days] = { from: before[:pause_duration_days], to: after[:pause_duration_days] }
      end
    else
      return nil
    end

    AuditLog.log(action: action, user: @user, actor_type: "user", metadata: metadata, request: request)

    change = { kind: action }
    change[:fields] = metadata[:changed_fields] if metadata[:changed_fields]
    change
  end

  # A wrong recovery code on one of the actions that ask for it. The code
  # itself is never logged.
  def log_invalid_recovery_code(attempted_action)
    AuditLog.log(
      action: "recovery_code_invalid",
      user: current_user,
      actor_type: "user",
      metadata: { attempted_action: attempted_action },
      request: request
    )
  end

  def account_params
    user_params = params.require(:user).permit(
      :checkin_interval_days,
      :checkin_attempts,
      :checkin_attempt_interval_days,
      trusted_contact_attributes: [
        :id,
        :name,
        :email,
        :pause_duration_days,
        :locale,
        :_destroy
      ]
    )

    convert_days_to_hours(user_params)
  end

  def convert_days_to_hours(user_params)
    days_to_hours(user_params, {
      checkin_interval_days: :checkin_interval_hours,
      checkin_attempt_interval_days: :checkin_attempt_interval_hours,
      pause_duration_days: :pause_duration_hours
    })

    trusted_contact = user_params[:trusted_contact_attributes]
    if trusted_contact
      days_to_hours(trusted_contact, {
        pause_duration_days: :pause_duration_hours
      })
    end

    user_params
  end

  def days_to_hours(params_hash, mapping)
    mapping.each do |day_key, hour_key|
      next unless params_hash.key?(day_key)

      day_value = params_hash.delete(day_key)

      if day_value.blank?
        params_hash[hour_key] = nil
        next
      end

      params_hash[hour_key] = day_value.to_f.round * 24
    end
  end

  def render_recovery_code_dashboard(recovery_code)
    @user = current_user
    @recipients_count = current_user.recipients.accepted.count
    @messages_count = current_user.messages.count
    @has_active_messages = current_user.has_active_messages?
    @outdated_key_count = current_user.recipients.with_outdated_key.count
    @show_recovery_code = recovery_code

    flash.now[:notice] = "Recovery code generated. Save it in a safe place."
    render "dashboard/show", status: :ok
  end
end
