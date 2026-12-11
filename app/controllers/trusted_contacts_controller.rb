# frozen_string_literal: true

class TrustedContactsController < ApplicationController
  include PersonLocale

  layout "public"
  after_action :prevent_trusted_contact_caching

  # GET /trusted_contact/:token
  def show
    @trusted_contact = TrustedContact.find_by_token(params[:token])

    return refuse_link("not_found") if @trusted_contact.nil?

    speak_to(@trusted_contact)
    return refuse_link("no_delivery_pending", @trusted_contact.user) unless @trusted_contact.delivery_pending?

    @user = @trusted_contact.user
  end

  # POST /trusted_contact/:token/confirm
  def confirm
    trusted_contact = TrustedContact.find_by_token(params[:token])

    return refuse_link("not_found") if trusted_contact.nil?

    speak_to(trusted_contact)
    refusal = nil

    # Decided on what is stored now, under a lock: the link may have been
    # used, withdrawn or replaced, and the owner may have checked in, since
    # the page was opened.
    TrustedContact.transaction do
      trusted_contact.lock!

      refusal = "stale" unless trusted_contact_token_current?(trusted_contact, params[:token])
      refusal ||= "no_delivery_pending" unless trusted_contact.delivery_pending?
      raise ActiveRecord::Rollback if refusal

      trusted_contact.confirm!
    end

    return refuse_link(refusal, trusted_contact.user) if refusal

    AuditLog.log(
      action: "trusted_contact_pause_set",
      user: trusted_contact.user,
      actor_type: "trusted_contact",
      metadata: { trusted_contact_id: trusted_contact.id, paused_until: trusted_contact.paused_until&.iso8601 },
      request: request
    )

    AuditLog.log(
      action: "trusted_contact_confirmed",
      user: trusted_contact.user,
      actor_type: "trusted_contact",
      metadata: { trusted_contact_id: trusted_contact.id, paused_until: trusted_contact.paused_until&.iso8601 },
      request: request
    )

    TrustedContactMailer.confirmation_notice(trusted_contact.user, trusted_contact).deliver_later

    AuditLog.log(
      action: "trusted_contact_confirmation_notice_sent",
      user: trusted_contact.user,
      actor_type: "system",
      metadata: { trusted_contact_id: trusted_contact.id }
    )
    @trusted_contact = trusted_contact
    @user = trusted_contact.user
    render :success
  end

  private

  # One answer for every link that is not accepted, whatever the reason.
  def refuse_link(reason, user = nil)
    AuditLog.log(
      action: "trusted_contact_token_invalid",
      user: user,
      actor_type: "trusted_contact",
      metadata: { reason: reason },
      request: request
    )
    flash[:alert] = t("trusted_contacts.notices.invalid_link")
    redirect_to login_path
  end

  def trusted_contact_token_current?(trusted_contact, raw_token)
    digest = trusted_contact.token_digest
    expires_at = trusted_contact.token_expires_at

    return false if digest.blank? || expires_at.blank? || expires_at <= Time.current

    current_digest = Digest::SHA256.hexdigest(raw_token.to_s)
    return false unless digest.bytesize == current_digest.bytesize

    ActiveSupport::SecurityUtils.secure_compare(digest, current_digest)
  end

  def prevent_trusted_contact_caching
    set_no_store_cache_headers
  end
end
