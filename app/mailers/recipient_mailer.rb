# frozen_string_literal: true

class RecipientMailer < ApplicationMailer
  def invite(recipient, raw_token)
    @recipient = recipient
    @sender = recipient.user
    @invite_url = accept_invite_url(token: raw_token)
    @site_address = site_address
    @expires_in_days = AppConfig.invite_token_ttl_days
    @app_name = AppConfig.smtp_from_name

    mail(
      to: recipient.email,
      subject: "#{@sender.email} has added you as a recipient on #{@app_name}"
    )
  end

  # Asks an accepted recipient with an older key to move to the current one,
  # on the author's request.
  def key_update_request(recipient, raw_token)
    @recipient = recipient
    @sender = recipient.user
    @key_update_url = key_update_url(token: raw_token)
    @site_address = site_address
    @expires_in_days = AppConfig.key_update_token_ttl_days
    @app_name = AppConfig.smtp_from_name

    mail(
      to: recipient.email,
      subject: "#{@sender.email} asks you to update your encryption key on #{@app_name}"
    )
  end

  def delivery(recipient, raw_token, available_count, delayed_message_recipients = [])
    @recipient = recipient
    @sender = recipient.user
    @delivery_url = delivery_url(token: raw_token)
    @available_count = available_count
    @delayed_message_recipients = delayed_message_recipients
    @total_count = available_count + delayed_message_recipients.count
    @app_name = AppConfig.smtp_from_name

    mail(
      to: recipient.email,
      subject: "You have #{@total_count} message#{'s' if @total_count > 1} waiting on #{@app_name}"
    )
  end

  # Notify the sender that a recipient has accepted their invite
  def accepted_notice(recipient)
    @recipient = recipient
    @sender = recipient.user
    @app_name = AppConfig.smtp_from_name
    @accepted_at = recipient.accepted_at

    mail(
      to: @sender.email,
      subject: "#{@recipient.display_name} accepted your invite on #{@app_name}"
    )
  end

  private

  # The address of this site as the pages print it for the recipient to
  # check, e.g. "https://lastsignal.example.com".
  def site_address
    root_url.chomp("/")
  end
end
