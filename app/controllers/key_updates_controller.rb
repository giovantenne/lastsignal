# frozen_string_literal: true

# The page a recipient with an older key reaches from the key update email.
# Their browser derives both keys from their passphrase, re-wraps every
# envelope they have for the new key and proves it holds the old private
# key; the server stores the result in one transaction
# (Recipient#apply_key_update!). The page gets the recipient's envelopes,
# never a message's ciphertext.
class KeyUpdatesController < ApplicationController
  layout "public"
  after_action :prevent_key_update_caching

  INVALID_LINK = "This key update link is not valid. It may have been used already or replaced by a newer one."

  REFUSALS = {
    link_invalid: [ :gone, "This link has expired or was already used. Ask the sender for a new one." ],
    sender_delivered: [ :forbidden, "The sender's account is read-only now, so your key cannot be updated. " \
                                    "Your messages still open with your passphrase." ],
    unsupported_key_version: [ :unprocessable_entity, "Unsupported key version. Please reload the page and try again." ],
    envelope_not_rewrapped: [ :unprocessable_entity, "Every message must be moved to the new key. Please reload the page and try again." ],
    proof_invalid: [ :unprocessable_entity, "Your key could not be verified. Please reload the page and try again." ],
    envelopes_changed: [ :conflict, "Your messages changed while this page was open. " \
                                    "Please reload the page and enter your passphrase again." ],
    incomplete: [ :internal_server_error, "Your key could not be updated. Nothing was changed. Please try again later." ]
  }.freeze

  # GET /key_update/:token
  def show
    @recipient = Recipient.find_by_key_update_token(params[:token])

    if @recipient.nil?
      log_invalid_token("not_found")
      flash[:alert] = INVALID_LINK
      redirect_to login_path
      return
    end

    unless @recipient.key_update_valid?
      log_invalid_token(@recipient.needs_key_update? ? "expired" : "used", user: @recipient.user)
      if @recipient.accepted? && !@recipient.needs_key_update?
        flash[:notice] = "Your key is already up to date."
      else
        flash[:alert] = "This link has expired. Ask the sender for a new one."
      end
      redirect_to login_path
      return
    end

    if @recipient.user.delivered?
      log_invalid_token("sender_delivered", user: @recipient.user)
      flash[:alert] = REFUSALS[:sender_delivered].last
      redirect_to login_path
      return
    end

    @sender_email = @recipient.user.email
    @recipient_key = @recipient.recipient_key
    @envelopes = @recipient.key_update_envelopes.map do |message_recipient|
      message_recipient.slice(:id, :encrypted_msg_key_b64u, :envelope_algo, :envelope_version)
    end
    @challenge_b64u = KeyUpdateProof.challenge_b64u(@recipient.key_update_token_digest)
  end

  # POST /key_update/:token
  def update
    recipient = Recipient.find_by_key_update_token(params[:token])

    if recipient.nil?
      log_invalid_token("not_found")
      render json: { error: INVALID_LINK }, status: :not_found
      return
    end

    envelopes = parse_envelopes(params[:envelopes])
    key_version = Integer(params[:key_version].to_s, exception: false)

    if envelopes.nil? || !params[:public_key_b64u].is_a?(String) || !params[:proof_b64u].is_a?(String)
      render json: { error: "Missing or malformed parameters." }, status: :unprocessable_entity
      return
    end

    recipient.apply_key_update!(
      raw_token: params[:token],
      public_key_b64u: params[:public_key_b64u],
      key_version: key_version,
      proof_b64u: params[:proof_b64u],
      envelopes: envelopes
    )

    # The update is committed: nothing after this may answer otherwise.
    log_key_updated(recipient, envelopes.size)
    render json: { success: true }
  rescue Recipient::KeyUpdateRefused => e
    # A second submission of a link that already worked changes nothing
    # and is told so, as a success.
    if e.reason == :already_updated
      render json: { success: true, already_updated: true }
      return
    end

    status, message = REFUSALS.fetch(e.reason)
    if e.reason == :link_invalid
      log_invalid_token("stale", user: recipient.user)
    else
      log_refusal(recipient, e.reason.to_s)
    end
    render json: { error: message }, status: status
  rescue ActiveRecord::RecordInvalid => e
    log_refusal(recipient, "invalid")
    render json: {
      error: "Your key could not be updated, and nothing was changed. Please let #{recipient.user.email} know: " +
             (e.record&.errors&.full_messages.presence || [ e.message ]).to_sentence
    }, status: :unprocessable_entity
  rescue ActiveRecord::RecordNotFound
    # The author removed the recipient between the lookup and the update.
    log_invalid_token("not_found")
    render json: { error: INVALID_LINK }, status: :not_found
  end

  private

  # The page posts JSON: an array of objects with an integer id and string
  # fields. Returns nil for anything else; formats and sizes are checked by
  # the models.
  def parse_envelopes(raw)
    return [] if raw.nil?
    return nil unless raw.is_a?(Array)

    raw.map do |envelope|
      return nil unless envelope.is_a?(ActionController::Parameters)

      parsed = {
        id: envelope[:id],
        previous_encrypted_msg_key_b64u: envelope[:previous_encrypted_msg_key_b64u],
        encrypted_msg_key_b64u: envelope[:encrypted_msg_key_b64u],
        envelope_algo: envelope[:envelope_algo],
        envelope_version: envelope[:envelope_version]
      }
      return nil unless parsed[:id].is_a?(Integer) && parsed[:envelope_version].is_a?(Integer)
      return nil unless parsed.values_at(:previous_encrypted_msg_key_b64u, :encrypted_msg_key_b64u, :envelope_algo).all?(String)

      parsed
    end
  end

  def log_invalid_token(reason, user: nil)
    AuditLog.log(
      action: "key_update_token_invalid",
      user: user,
      actor_type: "recipient",
      metadata: { reason: reason },
      request: request
    )
  end

  def log_key_updated(recipient, envelopes_count)
    AuditLog.log(
      action: "recipient_key_updated",
      user: recipient.user,
      actor_type: "recipient",
      metadata: { recipient_id: recipient.id, envelopes_count: envelopes_count },
      request: request
    )
  rescue StandardError => e
    Rails.logger.error("Audit log for a committed key update failed: #{e.class}: #{e.message}")
  end

  def log_refusal(recipient, reason)
    AuditLog.log(
      action: "recipient_key_update_refused",
      user: recipient.user,
      actor_type: "recipient",
      metadata: { recipient_id: recipient.id, reason: reason },
      request: request
    )
  end

  def prevent_key_update_caching
    set_no_store_cache_headers
  end
end
