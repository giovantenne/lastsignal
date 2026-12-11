# frozen_string_literal: true

class InvitesController < ApplicationController
  include PersonLocale

  layout "public"
  after_action :prevent_invite_caching

  # GET /invites/:token
  def show
    @recipient = Recipient.find_by_invite_token(params[:token])

    if @recipient.nil?
      AuditLog.log(
        action: "invite_token_invalid",
        actor_type: "recipient",
        metadata: { reason: "not_found" },
        request: request
      )
      flash[:alert] = t("invites.notices.invalid_link")
      redirect_to login_path
      return
    end

    speak_to(@recipient)

    unless @recipient.invite_valid?
      AuditLog.log(
        action: "invite_token_invalid",
        user: @recipient.user,
        actor_type: "recipient",
        metadata: { reason: "expired" },
        request: request
      )
      if @recipient.accepted?
        flash[:notice] = t("invites.notices.already_accepted")
      else
        flash[:alert] = t("invites.notices.expired")
      end
      redirect_to login_path
      return
    end

    @sender_email = @recipient.user.email
    @kdf_params = AppConfig.kdf_params
    @kdf_salt_b64u = generate_kdf_salt
  end

  # POST /invites/:token
  def accept
    @recipient = Recipient.find_by_invite_token(params[:token])

    if @recipient.nil?
      AuditLog.log(
        action: "invite_token_invalid",
        actor_type: "recipient",
        metadata: { reason: "not_found" },
        request: request
      )
      render json: { error: t("invites.notices.invalid_link") }, status: :not_found
      return
    end

    speak_to(@recipient)

    unless @recipient.invite_valid?
      AuditLog.log(
        action: "invite_token_invalid",
        user: @recipient.user,
        actor_type: "recipient",
        metadata: { reason: "expired" },
        request: request
      )
      render json: { error: t("invites.notices.expired_or_used") }, status: :gone
      return
    end

    # Validate required params
    public_key_b64u = params[:public_key_b64u]
    kdf_salt_b64u = params[:kdf_salt_b64u]
    kdf_params = params[:kdf_params]
    passphrase_hint = params[:passphrase_hint]

    if public_key_b64u.blank? || kdf_salt_b64u.blank? || kdf_params.blank?
      render json: { error: t("invites.notices.missing_parameters") }, status: :unprocessable_entity
      return
    end

    kdf_params = normalize_kdf_params(kdf_params)

    if kdf_params.nil?
      render json: { error: t("invites.notices.invalid_kdf_params") }, status: :unprocessable_entity
      return
    end

    # An invite page served before key versions existed sends none and
    # derives a version 1 key. Only the current version is registered (also
    # enforced by RecipientKey); the invite stays valid, so reloading the page
    # and trying again works.
    key_version = params.key?(:key_version) ? Integer(params[:key_version].to_s, exception: false) : 1

    unless key_version == RecipientKey::CURRENT_KEY_VERSION
      render json: { error: t("invites.notices.unsupported_key_version") }, status: :unprocessable_entity
      return
    end

    begin
      token_stale = false

      Recipient.transaction do
        @recipient.lock!

        unless invite_token_current?(@recipient, params[:token]) && @recipient.invite_valid?
          token_stale = true
          raise ActiveRecord::Rollback
        end

        @recipient.accept!(
          public_key_b64u: public_key_b64u,
          kdf_salt_b64u: kdf_salt_b64u,
          kdf_params: kdf_params,
          key_version: key_version,
          passphrase_hint: passphrase_hint
        )
      end

      if token_stale
        AuditLog.log(
          action: "invite_token_invalid",
          user: @recipient.user,
          actor_type: "recipient",
          metadata: { reason: "stale" },
          request: request
        )
        render json: { error: t("invites.notices.expired_or_used") }, status: :gone
        return
      end

      AuditLog.log(
        action: "recipient_accepted",
        user: @recipient.user,
        metadata: { recipient_id: @recipient.id },
        request: request
      )

      # Notify the sender that their recipient has accepted
      RecipientMailer.accepted_notice(@recipient).deliver_later

      render json: { success: true, message: t("invites.notices.registered") }
    rescue ActiveRecord::RecordInvalid => e
      render json: { error: e.message }, status: :unprocessable_entity
    end
  end

  private

  def invite_token_current?(recipient, raw_token)
    digest = recipient.invite_token_digest
    return false if digest.blank?

    current_digest = Digest::SHA256.hexdigest(raw_token.to_s)
    return false unless digest.bytesize == current_digest.bytesize

    ActiveSupport::SecurityUtils.secure_compare(digest, current_digest)
  end

  # The invite page posts JSON, so kdf_params arrives as nested parameters;
  # a JSON string is accepted too. Anything that is not an object is rejected
  # here, the values themselves are validated by RecipientKey.
  def normalize_kdf_params(raw)
    parsed =
      case raw
      when ActionController::Parameters then raw.to_unsafe_h
      when String then JSON.parse(raw)
      end

    parsed if parsed.is_a?(Hash)
  rescue JSON::ParserError
    nil
  end

  def generate_kdf_salt
    # Generate 16 bytes of random salt, encode as base64url
    Base64.urlsafe_encode64(SecureRandom.random_bytes(16), padding: false)
  end

  def prevent_invite_caching
    set_no_store_cache_headers
  end
end
