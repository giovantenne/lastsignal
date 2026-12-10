# frozen_string_literal: true

class CheckinMailer < ApplicationMailer
  # The times these emails tell (the next reminder, the delivery) are worked
  # out when the email is decided and given to it. An email is rendered
  # later, by a worker of the queue, which is another database: read from
  # the account then, a time can be missing or stale (the account's
  # transaction not committed yet) or belong to a later change. Without it,
  # as in jobs queued by an earlier version, the account is read.
  def reminder(user, raw_token, attempt_number:, attempt_total:, next_attempt_at: nil)
    @user = user
    @checkin_url = confirm_checkin_url(token: raw_token)
    @next_checkin_at = user.next_checkin_at
    @attempt_number = attempt_number
    @attempt_total = attempt_total
    @next_attempt_at = next_attempt_at || user.next_attempt_due_at
    @app_name = AppConfig.smtp_from_name

    mail(
      to: user.email,
      subject: "Check-in reminder from #{@app_name}"
    )
  end

  def grace_period_warning(user, raw_token, attempt_number:, attempt_total:, next_attempt_at: nil)
    @user = user
    @attempt_number = attempt_number
    @attempt_total = attempt_total
    @next_attempt_at = next_attempt_at || user.next_attempt_due_at
    @checkin_url = confirm_checkin_url(token: raw_token)
    @login_url = login_url
    @app_name = AppConfig.smtp_from_name

    mail(
      to: user.email,
      subject: "Action required: You missed your #{@app_name} check-in"
    )
  end

  def cooldown_warning(user, raw_token, attempt_number:, attempt_total:, delivery_due_at: nil)
    @user = user
    @checkin_url = confirm_checkin_url(token: raw_token)
    @attempt_number = attempt_number
    @attempt_total = attempt_total
    @delivery_due_at = delivery_due_at || user.delivery_due_at
    @app_name = AppConfig.smtp_from_name

    mail(
      to: user.email,
      subject: "URGENT: Your #{@app_name} messages will be delivered soon"
    )
  end

  def delivery_notice(user, recipient_emails)
    @user = user
    @delivered_at = user.delivered_at
    @recipient_emails = recipient_emails
    @app_name = AppConfig.smtp_from_name

    mail(
      to: user.email,
      subject: "Your #{@app_name} messages were delivered to recipients"
    )
  end

  def reset_after_delivery_notice(user)
    @user = user
    @next_checkin_at = user.next_checkin_at
    @login_url = login_url
    @app_name = AppConfig.smtp_from_name

    mail(
      to: user.email,
      subject: "Your #{@app_name} account was reset to active"
    )
  end
end
