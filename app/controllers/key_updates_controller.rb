# frozen_string_literal: true

# The page a recipient with an older key reaches from the key update email.
# It is served with what the browser needs to derive the key from the
# passphrase (salt, parameters, hint) and the link's challenge, but nothing
# that depends on the key: whoever reads the link has nothing to test
# passphrase guesses against. The browser derives the old key and proves it
# holds it (unlock, Recipient#unlock_key_update!), which a wrong passphrase
# cannot do: those are counted, and a link takes only a few. Only then does
# the page get the recipient's envelopes, never a message's ciphertext; it
# re-wraps every one for the new key and proves the old key again over what
# it submits, and the server stores the result in one transaction
# (Recipient#apply_key_update!).
class KeyUpdatesController < ApplicationController
  layout "public"
  after_action :prevent_key_update_caching

  INVALID_LINK = "This key update link is not valid. It may have been used already or replaced by a newer one."
  LOCKED_LINK = "This link no longer works because a wrong passphrase was entered too many times. " \
                "Ask the sender to send you a new one."

  REFUSALS = {
    link_invalid: [ :gone, "This link has expired or was already used. Ask the sender for a new one." ],
    link_locked: [ :gone, LOCKED_LINK ],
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
      log_invalid_token(invalid_link_reason(@recipient), user: @recipient.user)
      if @recipient.accepted? && !@recipient.needs_key_update?
        flash[:notice] = "Your key is already up to date."
      elsif @recipient.key_update_locked?
        flash[:alert] = LOCKED_LINK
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

    # Nothing here may depend on the recipient's key: no public key, no
    # envelope. The challenge depends only on the link.
    @sender_email = @recipient.user.email
    @recipient_key = @recipient.recipient_key
    @challenge_b64u = KeyUpdateProof.challenge_b64u(@recipient.key_update_token_digest)
  end

  # POST /key_update/:token/unlock
  # The recipient's envelopes, for a page that proves it derived the stored
  # key (KeyUpdateProof.unlock_valid?). A wrong passphrase is answered with
  # how many more tries the link takes, and nothing else.
  def unlock
    recipient = Recipient.find_by_key_update_token(params[:token])

    if recipient.nil?
      log_invalid_token("not_found")
      render json: { error: INVALID_LINK }, status: :not_found
      return
    end

    unless params[:proof_b64u].is_a?(String)
      render json: { error: "Missing or malformed parameters." }, status: :unprocessable_entity
      return
    end

    envelopes = recipient.unlock_key_update!(raw_token: params[:token], proof_b64u: params[:proof_b64u])
    render json: {
      envelopes: envelopes.map { |mr| mr.slice(:id, :encrypted_msg_key_b64u, :envelope_algo, :envelope_version) }
    }
  rescue Recipient::KeyUpdateRefused => e
    case e.reason
    when :already_updated
      # A second tab, or a page opened again after the update.
      render json: { success: true, already_updated: true }
    when :unlock_invalid
      log_failed_unlock(recipient, e.attempts_left)
      log_link_locked(recipient) if e.attempts_left.zero?
      render json: { error: wrong_passphrase_message(e.attempts_left, recipient.user.email), locked: e.attempts_left.zero? },
             status: :unprocessable_entity
    else
      refuse(recipient, e.reason)
    end
  rescue ActiveRecord::RecordNotFound
    # The author removed the recipient between the lookup and the unlock.
    log_invalid_token("not_found")
    render json: { error: INVALID_LINK }, status: :not_found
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

    # A refused proof was counted as a wrong passphrase, and may have been
    # the one that locked the link.
    if e.reason == :proof_invalid && e.attempts_left.zero?
      log_refusal(recipient, "proof_invalid")
      log_link_locked(recipient)
      render json: { error: LOCKED_LINK, locked: true }, status: :gone
      return
    end

    refuse(recipient, e.reason)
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

  # Answers a refused key update request with the message for its reason.
  # locked tells the page that this link will not work again.
  def refuse(recipient, reason)
    status, message = REFUSALS.fetch(reason)
    case reason
    when :link_invalid then log_invalid_token("stale", user: recipient.user)
    when :link_locked then log_invalid_token("locked", user: recipient.user)
    else log_refusal(recipient, reason.to_s)
    end
    render json: { error: message, locked: reason == :link_locked }, status: status
  end

  def invalid_link_reason(recipient)
    if !recipient.needs_key_update? then "used"
    elsif recipient.key_update_locked? then "locked"
    else "expired"
    end
  end

  # The limit is public and whoever guesses can count their own tries, so
  # the number left tells them nothing about the passphrase; it tells the
  # recipient to take care before the link stops working.
  def wrong_passphrase_message(attempts_left, sender_email)
    case attempts_left
    when 0
      "That passphrase does not match your key, and this link allows no more tries, so it no longer works. " \
        "Nothing was changed. Ask #{sender_email} to send you a new link."
    when 1
      "That passphrase does not match your key. Check it and try again: this link allows one more try."
    else
      "That passphrase does not match your key. Check it and try again: this link allows #{attempts_left} more tries."
    end
  end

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

  # Which recipient and how many tries the link has left: no token, no
  # proof.
  def log_failed_unlock(recipient, attempts_left)
    AuditLog.log(
      action: "key_update_unlock_failed",
      user: recipient.user,
      actor_type: "recipient",
      metadata: { recipient_id: recipient.id, attempts_left: attempts_left },
      request: request
    )
  end

  def log_link_locked(recipient)
    AuditLog.log(
      action: "key_update_link_locked",
      user: recipient.user,
      actor_type: "recipient",
      metadata: { recipient_id: recipient.id, failed_attempts: Recipient::KEY_UPDATE_MAX_FAILED_ATTEMPTS },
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
