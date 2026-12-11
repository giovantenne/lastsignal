# frozen_string_literal: true

class Recipient < ApplicationRecord
  include HasLocale

  belongs_to :user
  has_one :recipient_key, dependent: :destroy
  has_many :message_recipients, dependent: :destroy
  has_many :messages, through: :message_recipients
  has_many :delivery_tokens, dependent: :destroy

  enum :state, {
    invited: "invited",
    accepted: "accepted"
  }, default: :invited

  def self.limit_reached_message
    "An account can have at most #{AppConfig.recipients_per_user_max} recipients."
  end

  validates :email, presence: true,
                    format: { with: URI::MailTo::EMAIL_REGEXP }
  validates :email, uniqueness: { scope: :user_id, case_sensitive: false }
  validates :email, length: { maximum: AppConfig.email_max_length }, if: :will_save_change_to_email?
  validates :name, length: { maximum: AppConfig.name_max_length }, allow_nil: true, if: :will_save_change_to_name?
  validates :passphrase_hint, length: { maximum: 280 }, allow_blank: true
  validate :recipients_per_user_within_limit, on: :create

  before_validation :normalize_email
  before_validation :normalize_passphrase_hint
  # Links already sent went to the old address, and whoever reads that
  # mailbox is not the recipient any more.
  before_update :forget_sent_links, if: :will_save_change_to_email?

  scope :with_keys, -> { accepted.joins(:recipient_key) }
  # Accepted recipients whose key is of an older version than the one new
  # keys get. Only they can move it: it derives from their passphrase.
  scope :with_outdated_key, -> {
    with_keys.where(recipient_keys: { key_version: ...RecipientKey::CURRENT_KEY_VERSION })
  }

  # Wrong passphrases a key update link takes before it stops working
  # (key_update_locked?). The page that the link opens gives nothing to test
  # a passphrase against, so the server is the one that tells a wrong one
  # apart, and each guess is one of these. A person who mistypes has room
  # for a few tries; someone who only has the link gets five guesses per
  # link the author sends.
  KEY_UPDATE_MAX_FAILED_ATTEMPTS = 5

  # Why a key update was refused, for the page to explain. attempts_left is
  # set when a proof was refused and counted: how many more the link takes.
  class KeyUpdateRefused < StandardError
    attr_reader :reason, :attempts_left

    def initialize(reason, attempts_left: nil)
      @reason = reason
      @attempts_left = attempts_left
      super(reason.to_s)
    end
  end

  # Generate invite token and set expiration. Without the recipient's own
  # validations, as for the key update link below.
  def generate_invite_token!
    raw_token = SecureRandom.urlsafe_base64(32)
    now = Time.current

    update_columns(
      invite_token_digest: self.class.digest(raw_token),
      invite_sent_at: now,
      invite_expires_at: now + AppConfig.invite_token_ttl_days.days,
      updated_at: now
    )

    raw_token
  end

  # Find recipient by raw invite token
  def self.find_by_invite_token(raw_token)
    return nil if raw_token.blank?

    find_by(invite_token_digest: digest(raw_token))
  end

  # Check if invite is still valid
  def invite_valid?
    invited? &&
      invite_token_digest.present? &&
      invite_expires_at.present? &&
      invite_expires_at > Time.current
  end

  # Accept the invite and store the public key. key_version is the version
  # the browser says it derived the key with; RecipientKey accepts only the
  # current one.
  def accept!(public_key_b64u:, kdf_salt_b64u:, kdf_params:, key_version:, passphrase_hint: nil)
    transaction do
      create_recipient_key!(
        public_key_b64u: public_key_b64u,
        kdf_salt_b64u: kdf_salt_b64u,
        kdf_params: kdf_params,
        key_version: key_version
      )

      update!(
        state: :accepted,
        accepted_at: Time.current,
        invite_token_digest: nil, # Invalidate token after use
        passphrase_hint: passphrase_hint.presence
      )
    end
  end

  # --- Key update -------------------------------------------------------------
  # A recipient who accepted before the current key version keeps their old
  # key until they move it themselves: it derives from their passphrase. The
  # author asks for it (RecipientsController#request_key_update), which
  # emails the recipient a one-time link; on that page their browser derives
  # the new key from the same passphrase and salt and re-wraps every envelope
  # they have (KeyUpdatesController).

  def needs_key_update?
    accepted? && recipient_key.present? && recipient_key.key_version < RecipientKey::CURRENT_KEY_VERSION
  end

  # Returns the raw token for the email. A new link replaces the previous one
  # and starts again with every try. Without the recipient's own
  # validations: nothing they check changes here, and an email or hint that
  # today's rules would refuse must not keep the recipient on the old key.
  def generate_key_update_token!
    raw_token = SecureRandom.urlsafe_base64(32)
    now = Time.current

    update_columns(
      key_update_token_digest: self.class.digest(raw_token),
      key_update_sent_at: now,
      key_update_expires_at: now + AppConfig.key_update_token_ttl_days.days,
      key_update_failed_attempts: 0,
      updated_at: now
    )

    raw_token
  end

  def self.find_by_key_update_token(raw_token)
    return nil if raw_token.blank?

    find_by(key_update_token_digest: digest(raw_token))
  end

  def key_update_valid?
    needs_key_update? &&
      key_update_token_digest.present? &&
      key_update_expires_at.present? &&
      key_update_expires_at > Time.current &&
      !key_update_locked?
  end

  # The current link took too many wrong passphrases: only a new one works.
  def key_update_locked?
    key_update_failed_attempts >= KEY_UPDATE_MAX_FAILED_ATTEMPTS
  end

  def key_update_attempts_left
    [ KEY_UPDATE_MAX_FAILED_ATTEMPTS - key_update_failed_attempts, 0 ].max
  end

  def key_update_token_current?(raw_token)
    return false if key_update_token_digest.blank?

    ActiveSupport::SecurityUtils.secure_compare(key_update_token_digest, self.class.digest(raw_token.to_s))
  end

  # The envelopes the key update page re-wraps: every one the recipient has.
  def key_update_envelopes
    message_recipients.order(:id)
  end

  # Checks the unlock proof (KeyUpdateProof.unlock_valid?) and returns the
  # envelopes the page is to re-wrap, the first thing the page gets that
  # depends on the recipient's key. Raises KeyUpdateRefused.
  #
  # A refused proof is a wrong passphrase, and is counted. The check and the
  # count happen in one transaction, after the lock and on what is stored
  # then (as in apply_key_update!, SQLite's write lock serialises them), so
  # attempts sent in parallel are counted one after the other and none is
  # checked once the link is locked. A proof that verifies changes nothing:
  # it neither uses up a try, so the recipient can reload the page and
  # unlock again, nor gives tries back, so a link takes at most
  # KEY_UPDATE_MAX_FAILED_ATTEMPTS wrong passphrases in all.
  def unlock_key_update!(raw_token:, proof_b64u:)
    attempts_left = nil
    envelopes = transaction do
      lock!
      check_key_update_link!(raw_token)

      proven = KeyUpdateProof.unlock_valid?(
        token_digest: key_update_token_digest,
        old_public_key_b64u: recipient_key.public_key_b64u,
        proof_b64u: proof_b64u
      )
      # Returns normally, so the count is committed.
      next key_update_envelopes.to_a if proven

      attempts_left = count_failed_key_update_attempt!
      nil
    end
    raise KeyUpdateRefused.new(:unlock_invalid, attempts_left: attempts_left) if envelopes.nil?

    envelopes
  end

  # Moves the recipient to the key their browser derived and stores the
  # envelopes it re-wrapped, all or nothing. Each envelope names the row it
  # replaces by id and by the envelope the page was given for it:
  #   [{ id:, previous_encrypted_msg_key_b64u:, encrypted_msg_key_b64u:, envelope_algo:, envelope_version: }]
  # Raises KeyUpdateRefused, or ActiveRecord::RecordInvalid when the new key
  # or an envelope fails the checks every key and envelope get.
  #
  # On success the link is spent by expiring it, not by forgetting it: it
  # can never be valid again, but a second submission of it (a retry after a
  # lost response, a second tab) is told the key is already updated
  # (KeyUpdateRefused :already_updated) instead of failing, and so is the
  # recipient who opens it again. CleanupExpiredTokensJob forgets it later.
  #
  # Everything is checked inside the transaction, after the lock. SQLite
  # transactions are IMMEDIATE here (Rails' default): each takes the
  # database's write lock when it begins, so no other write can commit
  # between these checks and the writes below. That closes the race with an
  # author saving a message to this recipient:
  # - saved first: Message#update_encrypted replaced the message's rows (new
  #   ids, envelopes sealed to a new message key), so the submitted set no
  #   longer matches the stored one and the update is refused;
  # - saved after: the row it creates is checked against the version 2 key,
  #   so a form still holding the version 1 key is refused
  #   (MessageRecipient#envelope_matches_recipient_key).
  # The row locks below are what other databases would need; SQLite ignores
  # them.
  #
  # A refused proof counts as a wrong passphrase, as in unlock_key_update!:
  # whoever has the link could otherwise send guesses here, where any answer
  # other than :proof_invalid would tell that the guess was right.
  def apply_key_update!(raw_token:, public_key_b64u:, key_version:, proof_b64u:, envelopes:)
    attempts_left = nil
    transaction do
      lock!
      check_key_update_link!(raw_token)
      raise KeyUpdateRefused.new(:unsupported_key_version) unless key_version == RecipientKey::CURRENT_KEY_VERSION
      # An envelope sent back as it was would not even be written, so it
      # would escape the checks below.
      unless envelopes.all? { |envelope| envelope[:envelope_version] == key_version }
        raise KeyUpdateRefused.new(:envelope_not_rewrapped)
      end

      key = recipient_key.lock!
      proven = KeyUpdateProof.valid?(
        token_digest: key_update_token_digest,
        old_public_key_b64u: key.public_key_b64u,
        new_public_key_b64u: public_key_b64u,
        envelopes: envelopes,
        proof_b64u: proof_b64u
      )
      unless proven
        # Returns normally, so the count is committed.
        attempts_left = count_failed_key_update_attempt!
        next
      end

      stored = message_recipients.order(:id).lock.to_a
      raise KeyUpdateRefused.new(:envelopes_changed) unless same_envelopes?(stored, envelopes)

      # The key first: each envelope is checked against it as it is written.
      # The salt and KDF parameters stay, the new key derives from them.
      key.update!(public_key_b64u: public_key_b64u, key_version: key_version)

      rewrapped = envelopes.index_by { |envelope| envelope[:id] }
      stored.each do |message_recipient|
        # same_envelopes? ensures there is one; the check below refuses the
        # update if a row was left as it was.
        envelope = rewrapped[message_recipient.id] or next
        message_recipient.recipient = self
        message_recipient.update!(
          encrypted_msg_key_b64u: envelope[:encrypted_msg_key_b64u],
          envelope_algo: envelope[:envelope_algo],
          envelope_version: envelope[:envelope_version]
        )
      end

      # The checks above already ensure it; a recipient left with anything
      # of the old version must never be committed.
      if key.reload.key_version != RecipientKey::CURRENT_KEY_VERSION ||
          message_recipients.where.not(envelope_version: RecipientKey::CURRENT_KEY_VERSION).exists?
        raise KeyUpdateRefused.new(:incomplete)
      end

      # Without the recipient's own validations: an email or hint that
      # today's rules would refuse must not undo the update.
      now = Time.current
      update_columns(key_update_expires_at: now, updated_at: now)
    end
    raise KeyUpdateRefused.new(:proof_invalid, attempts_left: attempts_left) if attempts_left
  end

  # The link is the current one and the key it was sent for has been
  # replaced by a current one: what a successful update leaves.
  def key_update_applied?(raw_token)
    key_update_token_current?(raw_token) && accepted? && recipient_key.present? && !needs_key_update?
  end

  # Check if recipient has a valid key for encryption
  def can_receive_messages?
    accepted? && recipient_key.present?
  end

  # Display name (fallback to email)
  def display_name
    name.presence || email
  end

  private

  # What both key update requests check first, inside their transaction and
  # after the lock. Raises KeyUpdateRefused.
  def check_key_update_link!(raw_token)
    raise KeyUpdateRefused.new(:already_updated) if key_update_applied?(raw_token)
    current = key_update_token_current?(raw_token)
    raise KeyUpdateRefused.new(:link_locked) if current && needs_key_update? && key_update_locked?
    raise KeyUpdateRefused.new(:link_invalid) unless current && key_update_valid?
    raise KeyUpdateRefused.new(:sender_delivered) if user.delivered?
  end

  # One more wrong passphrase on the current link, inside the caller's
  # transaction and after its lock. Returns the tries left.
  def count_failed_key_update_attempt!
    update_columns(key_update_failed_attempts: key_update_failed_attempts + 1)
    key_update_attempts_left
  end

  # The page must send one envelope for each row the recipient has now, and
  # each must name the envelope that row holds now. A row of the recipient
  # that the page did not know, or one the author replaced since, fails it,
  # and so do ids of anybody else's rows.
  def same_envelopes?(stored, submitted)
    return false unless submitted.map { |envelope| envelope[:id] }.sort == stored.map(&:id).sort

    replaced = submitted.index_by { |envelope| envelope[:id] }
    stored.all? do |message_recipient|
      replaced.fetch(message_recipient.id)[:previous_encrypted_msg_key_b64u] == message_recipient.encrypted_msg_key_b64u
    end
  end

  def normalize_email
    self.email = email&.downcase&.strip
  end

  def forget_sent_links
    self.invite_token_digest = nil
    self.invite_expires_at = nil
    self.key_update_token_digest = nil
    self.key_update_sent_at = nil
    self.key_update_expires_at = nil
    self.key_update_failed_attempts = 0
  end

  def normalize_passphrase_hint
    self.passphrase_hint = passphrase_hint&.strip.presence
  end

  def self.digest(raw_token)
    Digest::SHA256.hexdigest(raw_token)
  end

  def recipients_per_user_within_limit
    return unless user
    return if user.recipients.count < AppConfig.recipients_per_user_max

    errors.add(:base, self.class.limit_reached_message)
  end
end
