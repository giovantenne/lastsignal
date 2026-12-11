# frozen_string_literal: true

class User < ApplicationRecord
  # State machine: active -> grace -> cooldown -> delivered
  # Paused: user manually paused check-ins (or via emergency stop)
  enum :state, {
    active: "active",
    grace: "grace",
    cooldown: "cooldown",
    delivered: "delivered",
    paused: "paused"
  }, default: :active

  # Associations
  has_many :magic_link_tokens, dependent: :destroy
  has_many :messages, dependent: :destroy
  has_many :recipients, dependent: :destroy
  has_many :audit_logs, dependent: :nullify
  has_one :trusted_contact, dependent: :destroy

  # Validations
  validates :email, presence: true,
                    uniqueness: { case_sensitive: false },
                    length: { maximum: AppConfig.email_max_length, if: :will_save_change_to_email? },
                    format: { with: URI::MailTo::EMAIL_REGEXP }

  validates :checkin_interval_hours,
            numericality: {
              only_integer: true
            },
            allow_nil: true

  validates :checkin_attempts,
            numericality: {
              only_integer: true
            },
            allow_nil: true

  validates :checkin_attempt_interval_hours,
            numericality: {
              only_integer: true
            },
            allow_nil: true

  # Callbacks
  before_validation :normalize_email
  before_create :set_default_intervals
  after_create :schedule_first_checkin
  after_create :generate_recovery_code!

  validate :checkin_interval_days_range
  validate :checkin_attempts_range
  validate :checkin_attempt_interval_days_range

  # update_only: attributes sent without the contact's id edit the contact
  # instead of replacing the record, so they go through what TrustedContact
  # does when its address changes.
  accepts_nested_attributes_for :trusted_contact,
                                allow_destroy: true,
                                update_only: true,
                                reject_if: :trusted_contact_blank?

  # Scopes for check-in processing
  scope :with_active_messages, -> {
    joins(messages: { message_recipients: { recipient: :recipient_key } })
      .merge(Recipient.accepted)
      .distinct
  }

  scope :needing_initial_attempt, -> {
    where(state: :active)
      .where("next_checkin_at <= ?", Time.current)
  }

  scope :needing_followup_attempt, -> {
    where(state: [ :active, :grace, :cooldown ])
      .where.not(last_checkin_attempt_at: nil)
      .where(checkin_attempt_due_condition(:last_checkin_attempt_at))
  }

  scope :needing_delivery, -> {
    where(state: :cooldown)
      .where.not(cooldown_warning_sent_at: nil)
      .where(checkin_attempt_due_condition(:cooldown_warning_sent_at))
  }

  def self.find_by_external_checkin_token(raw_token)
    return nil if raw_token.blank?

    find_by(external_checkin_token_digest: Digest::SHA256.hexdigest(raw_token))
  end

  def self.checkin_attempt_due_condition(column)
    adapter = connection.adapter_name.downcase
    column_node = arel_table[column]
    interval_hours = Arel::Nodes::NamedFunction.new(
      "COALESCE",
      [ arel_table[:checkin_attempt_interval_hours], AppConfig.checkin_default_attempt_interval_hours ]
    )

    if adapter.include?("sqlite")
      prefix = Arel::Nodes::InfixOperation.new("||", Arel.sql("'+'"), interval_hours)
      modifier = Arel::Nodes::InfixOperation.new("||", prefix, Arel.sql("' hours'"))
      Arel::Nodes::NamedFunction.new("datetime", [ column_node, modifier ])
        .lteq(Time.current)
    else
      interval = Arel::Nodes::InfixOperation.new("*", interval_hours, Arel.sql("INTERVAL '1 hour'"))
      Arel::Nodes::InfixOperation.new("+", column_node, interval)
        .lteq(Time.current)
    end
  end

  def checkin_interval_days_range
    validate_days_range(
      value: checkin_interval_hours,
      min_hours: AppConfig.checkin_min_interval_hours,
      max_hours: AppConfig.checkin_max_interval_hours,
      attribute: :checkin_interval_days
    )
  end

  def checkin_attempts_range
    return if checkin_attempts.nil?

    min_attempts = AppConfig.checkin_min_attempts
    max_attempts = AppConfig.checkin_max_attempts

    if checkin_attempts < min_attempts
      errors.add(:checkin_attempts, "must be at least #{min_attempts}")
    elsif checkin_attempts > max_attempts
      errors.add(:checkin_attempts, "must be at most #{max_attempts}")
    end
  end

  def checkin_attempt_interval_days_range
    validate_days_range(
      value: checkin_attempt_interval_hours,
      min_hours: AppConfig.checkin_min_attempt_interval_hours,
      max_hours: AppConfig.checkin_max_attempt_interval_hours,
      attribute: :checkin_attempt_interval_days
    )
  end

  def validate_days_range(value:, min_hours:, max_hours:, attribute:)
    return if value.nil?

    min_days = (min_hours / 24.0).round
    max_days = (max_hours / 24.0).round

    if value < min_hours
      errors.add(attribute, "must be at least #{min_days} days")
    elsif value > max_hours
      errors.add(attribute, "must be at most #{max_days} days")
    end
  end

  # Instance methods for check-in timing
  def effective_checkin_interval_hours
    checkin_interval_hours || AppConfig.checkin_default_interval_hours
  end

  def effective_checkin_attempts
    checkin_attempts || AppConfig.checkin_default_attempts
  end

  def effective_checkin_attempt_interval_hours
    checkin_attempt_interval_hours || AppConfig.checkin_default_attempt_interval_hours
  end

  def has_active_messages?
    messages.joins(message_recipients: { recipient: :recipient_key })
      .merge(Recipient.accepted)
      .exists?
  end

  # Check-in confirmation resets the cycle.
  # Like pausing and resuming below, it decides on the stored state, read
  # under a lock: a request that loaded the user a moment before delivery
  # must not write the account back out of the delivered state.
  def confirm_checkin!
    with_lock do
      reset_checkin_cycle! unless delivered?
    end
  end

  # Way out of the delivered state. Requires the recovery code (held offline)
  # so that someone with inbox access alone cannot pull delivered messages
  # from under recipients. Revokes every active delivery link, then starts a
  # fresh check-in cycle. Messages, recipients, trusted contact and settings
  # are kept. Returns true on success, false if not delivered or wrong code.
  def reset_after_delivery!(recovery_code:)
    return false unless delivered?
    return false unless verify_recovery_code(recovery_code)

    transaction do
      revoked_count = DeliveryToken.active.where(recipient_id: recipients.select(:id))
                                   .update_all(revoked_at: Time.current)
      previously_delivered_at = delivered_at

      reset_checkin_cycle!

      AuditLog.log(
        action: "state_reset_after_delivery",
        user: self,
        actor_type: "user",
        metadata: {
          delivered_at: previously_delivered_at&.iso8601,
          revoked_delivery_links: revoked_count
        }
      )
    end

    true
  end

  # State transition: cooldown -> delivered
  def mark_delivered!
    return unless cooldown?

    update!(
      state: :delivered,
      delivered_at: Time.current,
      checkin_token_digest: nil
    )
  end

  # Emergency stop using recovery code (no email required)
  # Sets state to paused since user likely lost email access
  def emergency_stop!
    pause!
  end

  # Pause check-ins (manual or via emergency stop)
  def pause!
    with_lock do
      next if paused? || delivered?

      update!(
        state: :paused,
        next_checkin_at: nil,
        checkin_token_digest: nil,
        checkin_attempts_sent: 0,
        last_checkin_attempt_at: nil
      )
    end
  end

  # Resume check-ins (requires login, proving email access)
  def unpause!
    return unless paused?

    confirm_checkin!
  end

  def resume_checkins_for_messages!
    with_lock do
      reset_checkin_cycle! unless paused? || delivered?
    end
  end

  def next_attempt_due_at
    return nil unless last_checkin_attempt_at

    last_checkin_attempt_at + effective_checkin_attempt_interval_hours.hours
  end

  # Recipients who are owed a delivery link and have none: they hold a key,
  # at least one message is sealed to it, and no link of theirs is active.
  def recipients_awaiting_delivery
    recipients.with_keys
      .where(id: MessageRecipient.select(:recipient_id))
      .where.not(id: DeliveryToken.active.select(:recipient_id))
  end

  def delivery_due_at
    return nil unless cooldown?
    return nil unless cooldown_warning_sent_at

    cooldown_warning_sent_at + effective_checkin_attempt_interval_hours.hours
  end

  def trusted_contact_pause_active?
    trusted_contact&.pause_active? || false
  end

  # The trusted contact's pause is running, or has ended and the contact has
  # not been pinged again yet (TrustedContact#holds_delivery?).
  def trusted_contact_holds_delivery?
    trusted_contact&.holds_delivery? || false
  end

  def external_checkin_enabled?
    external_checkin_token_digest.present?
  end

  def can_accept_external_checkin?
    active? || grace? || cooldown?
  end

  def generate_external_checkin_token!
    raw_token = SecureRandom.urlsafe_base64(32)

    update!(
      external_checkin_token_digest: Digest::SHA256.hexdigest(raw_token),
      external_checkin_token_generated_at: Time.current,
      external_checkin_last_used_at: nil
    )

    raw_token
  end

  def revoke_external_checkin_token!
    update!(
      external_checkin_token_digest: nil,
      external_checkin_token_generated_at: nil,
      external_checkin_last_used_at: nil
    )
  end

  def accept_external_checkin!
    return false unless can_accept_external_checkin?

    confirm_checkin!
    update_column(:external_checkin_last_used_at, Time.current)
    true
  end

  # Recovery code methods
  # Generate a new recovery code (returns plaintext, stores digest)
  # Format: XXXX-XXXX-XXXX-XXXX (16 alphanumeric chars, grouped)
  def generate_recovery_code!
    # Generate 16 random alphanumeric characters (case-insensitive for usability)
    raw_code = SecureRandom.alphanumeric(16).upcase
    formatted_code = raw_code.scan(/.{4}/).join("-")

    # Store digest (same pattern as tokens)
    self.recovery_code_digest = Digest::SHA256.hexdigest(raw_code)
    self.recovery_code_viewed_at = nil
    save!

    formatted_code
  end

  # Verify a recovery code (returns true/false, does NOT invalidate)
  def verify_recovery_code(code)
    return false if recovery_code_digest.blank?

    # Normalize: remove dashes, uppercase
    normalized = code.to_s.gsub("-", "").upcase
    digest = Digest::SHA256.hexdigest(normalized)

    ActiveSupport::SecurityUtils.secure_compare(digest, recovery_code_digest)
  end

  # Use recovery code for emergency stop (verifies, stops, regenerates)
  # Returns new recovery code on success, nil on failure.
  # Not on a delivered account: nothing is left to stop there, and its code
  # must stay the one the owner holds, because signing in no longer shows a
  # new one and a reset or a deletion asks for it.
  #
  # One step under one lock, on the stored account: the code is checked, the
  # state is read, check-ins are paused and the code is replaced. On a copy
  # loaded earlier, a delivery decided in the meantime would be "stopped"
  # after the fact (the pause skipped, the code replaced, success reported),
  # and a code already used would be taken again.
  def use_recovery_code!(code)
    with_lock do
      next nil unless verify_recovery_code(code)
      next nil if delivered?

      @state_before_emergency_stop = state
      emergency_stop!
      generate_recovery_code!
    end
  end

  # The state the last emergency stop found the account in, for the audit
  # log. `state_before_last_save` does not tell: the last save is the one of
  # the new recovery code.
  attr_reader :state_before_emergency_stop

  # Check if user has seen their recovery code
  def recovery_code_viewed?
    recovery_code_viewed_at.present?
  end

  # Mark recovery code as viewed
  def mark_recovery_code_viewed!
    update!(recovery_code_viewed_at: Time.current) unless recovery_code_viewed?
  end

  # What a saved account form means for the cycle in progress. Returns true
  # when the cycle was started again.
  #
  # Active: the next check-in is rescheduled with the new settings.
  #
  # Grace or cooldown: the reminders already sent and the delivery date
  # already announced were worked out with the old settings, and a trusted
  # contact that is removed may have been holding the delivery. Carrying on
  # from there with the new settings could deliver earlier than announced. The
  # owner is here, changing how check-ins work, so the cycle starts again as
  # it does after a check-in. A session can already pause check-ins
  # altogether, so this hands it nothing new.
  #
  # Decided on the stored state, read under a lock, like the other ways out
  # of grace and cooldown. The caller holds that lock from before the save
  # (AccountsController#update): between the save and this, the periodic job
  # could otherwise deliver on the new settings.
  def apply_checkin_setting_changes!(trusted_contact_removed: false)
    timing_changed = checkin_timing_changed?
    return false unless timing_changed || trusted_contact_removed

    with_lock do
      if active?
        reschedule_next_checkin! if timing_changed
        false
      elsif grace? || cooldown?
        reset_checkin_cycle!
      else
        false
      end
    end
  end

  # Decides on the stored state too: counting the reminders again on an
  # account that has meanwhile moved to grace would leave it there for good.
  def reschedule_next_checkin!
    with_lock do
      next unless active?

      base_time = last_checkin_confirmed_at || Time.current

      update_columns(
        next_checkin_at: base_time + effective_checkin_interval_hours.hours,
        checkin_attempts_sent: 0,
        last_checkin_attempt_at: nil
      )
    end
  end

  private

  # Whether the last save changed a check-in setting as it takes effect: a
  # blank setting stands for the default, so a default typed out or cleared
  # changes nothing. The account's audit entry and security notice compare
  # the same way, in the whole days the form writes, so a restart comes with
  # both.
  def checkin_timing_changed?
    defaults = {
      "checkin_interval_hours" => AppConfig.checkin_default_interval_hours,
      "checkin_attempts" => AppConfig.checkin_default_attempts,
      "checkin_attempt_interval_hours" => AppConfig.checkin_default_attempt_interval_hours
    }

    defaults.any? do |setting, default|
      before, after = saved_changes[setting]
      saved_changes.key?(setting) && (before || default) != (after || default)
    end
  end

  def reset_checkin_cycle!
    update!(
      state: :active,
      last_checkin_confirmed_at: Time.current,
      next_checkin_at: Time.current + effective_checkin_interval_hours.hours,
      cooldown_warning_sent_at: nil,
      delivery_notice_sent_at: nil,
      delivered_at: nil,
      checkin_token_digest: nil,
      checkin_attempts_sent: 0,
      last_checkin_attempt_at: nil
    )
    TrustedContact.end_cycle_for(self)
    true
  end

  def normalize_email
    self.email = email&.downcase&.strip
  end

  # The language select always sends a value, so it does not count: a form
  # with no contact filled in adds none.
  def trusted_contact_blank?(attrs)
    attrs.except(:locale).values.all?(&:blank?)
  end

  def set_default_intervals
    # nil means "use system defaults" - we don't need to set explicit values
    # The effective_* methods handle this
  end

  def schedule_first_checkin
    self.update_column(:next_checkin_at, Time.current + effective_checkin_interval_hours.hours)
  end
end
