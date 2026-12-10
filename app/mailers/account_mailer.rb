# frozen_string_literal: true

class AccountMailer < ApplicationMailer
  CHECKIN_SETTING_LABELS = {
    "checkin_interval_days" => "Check-in interval",
    "checkin_attempts" => "Reminder attempts",
    "checkin_attempt_interval_days" => "Attempt interval"
  }.freeze

  TRUSTED_CONTACT_FIELD_LABELS = {
    "name" => "name",
    "email" => "email address",
    "pause_duration_days" => "pause duration"
  }.freeze

  # Tells the author that something which could stop or redirect a delivery
  # was changed on their account, in case it was not them. Each change is a
  # hash with a :kind (see #describe_change) and, for some kinds, details.
  # Never a code or a token, nor the address of a recipient or trusted
  # contact: the notice only has to be recognised, the account shows the rest.
  def security_notice(user, changes, changed_at)
    @user = user
    @changes = changes.flat_map { |change| describe_change(change.with_indifferent_access) }
    @recovery_code_replaced = changes.any? { |change| change.with_indifferent_access[:kind] == "recovery_code_regenerated" }
    @changed_at = changed_at
    @login_url = login_url
    @emergency_url = emergency_url
    @app_name = AppConfig.smtp_from_name

    mail(
      to: user.email,
      subject: "Your #{@app_name} account was changed"
    )
  end

  private

  def describe_change(change)
    case change[:kind]
    when "recovery_code_regenerated"
      "Your recovery code was replaced. The code you saved before no longer works."
    when "external_checkin_token_generated"
      "A new external check-in token was created. Anyone who has it can check in for you. " \
        "Any earlier token no longer works."
    when "external_checkin_token_revoked"
      "Your external check-in token was revoked. Check-ins sent with it no longer count."
    when "emergency_stop"
      "The emergency stop was used with your recovery code. Check-ins are paused, and that code no longer " \
        "works: you will be shown a new one the next time you sign in."
    when "checkin_settings_changed"
      change[:settings].map { |setting, values| describe_setting_change(setting, values) }
    when "trusted_contact_added"
      "A trusted contact was added."
    when "trusted_contact_changed"
      fields = change[:fields].map { |field| TRUSTED_CONTACT_FIELD_LABELS.fetch(field) }
      "Your trusted contact's #{fields.to_sentence} #{fields.one? ? 'was' : 'were'} changed."
    when "trusted_contact_removed"
      "Your trusted contact was removed."
    when "checkin_cycle_restarted"
      "Reminders were running, so saving counted as a check-in: " \
        "the reminders stopped and a new check-in cycle started."
    when "checkins_paused"
      "Check-ins were paused. No reminders will be sent and no messages will be delivered " \
        "until check-ins are resumed."
    when "recipient_removed"
      if change[:recipient_name].present?
        "Your recipient #{change[:recipient_name]} was removed. Nothing will be delivered to them."
      else
        "One of your recipients was removed. Nothing will be delivered to them."
      end
    when "recipient_email_changed"
      if change[:recipient_name].present?
        "The email address of your recipient #{change[:recipient_name]} was changed."
      else
        "The email address of one of your recipients was changed."
      end
    else
      raise ArgumentError, "unknown change: #{change[:kind].inspect}"
    end
  end

  def describe_setting_change(setting, values)
    from = values["from"]
    to = values["to"]
    unit = setting == "checkin_attempts" ? "" : " #{'day'.pluralize(to)}"

    "#{CHECKIN_SETTING_LABELS.fetch(setting)} changed from #{from} to #{to}#{unit}."
  end
end
