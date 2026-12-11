# frozen_string_literal: true

class TrustedContact < ApplicationRecord
  include HasLocale

  belongs_to :user

  validates :email, presence: true, length: { maximum: AppConfig.email_max_length, if: :will_save_change_to_email? },
                    format: { with: URI::MailTo::EMAIL_REGEXP }
  validates :name, length: { maximum: AppConfig.name_max_length }, allow_nil: true, if: :will_save_change_to_name?
  validates :user_id, uniqueness: true
  validates :pause_duration_hours,
            numericality: {
              only_integer: true
            },
            allow_nil: true

  before_validation :normalize_email
  before_update :withdraw_authority, if: :will_save_change_to_email?

  validate :pause_duration_days_range

  def self.find_by_token(raw_token)
    return nil if raw_token.blank?

    contact = find_by(token_digest: digest(raw_token))
    return nil unless contact
    return nil if contact.token_expires_at.blank? || contact.token_expires_at <= Time.current

    contact
  end

  def generate_token!
    raw_token = SecureRandom.urlsafe_base64(32)
    update!(
      token_digest: self.class.digest(raw_token),
      token_expires_at: AppConfig.trusted_contact_token_ttl_hours.hours.from_now
    )

    raw_token
  end

  def confirm!
    update!(
      last_confirmed_at: Time.current,
      paused_until: Time.current + effective_pause_duration_hours.hours,
      token_digest: nil,
      token_expires_at: nil
    )
  end

  def pause_active?(now: Time.current)
    paused_until.present? && paused_until > now
  end

  # A pause holds a pending delivery while it lasts, and after that until
  # the periodic job has pinged the contact again, which is when the delivery
  # clock restarts (ProcessCheckinsJob#process_trusted_contact_pings). The
  # clock still shows the time from before the pause until then, so a
  # delivery decided on `pause_active?` alone would go out the moment the
  # pause ends, without the new ping and the wait that follows it.
  def holds_delivery?(now: Time.current)
    pause_holds_delivery?(paused_until, last_pinged_at, now: now)
  end

  # The link pauses a delivery that is about to happen: it is accepted only
  # while the account is in cooldown. Read from the database, not from a
  # user loaded earlier or from an earlier answer to the same query.
  def delivery_pending?
    self.class.uncached { User.cooldown.exists?(user_id) }
  end

  # The owner checked in: whatever the contact was asked or has granted
  # belongs to a cycle that is over.
  def self.end_cycle_for(user)
    where(user_id: user.id).update_all(token_digest: nil, token_expires_at: nil, paused_until: nil)
  end

  def effective_pause_duration_hours
    pause_duration_hours || AppConfig.trusted_contact_default_pause_duration_hours
  end

  private

  def normalize_email
    self.email = email&.downcase&.strip
  end

  # A new address is a new person. The link sent to the previous one stops
  # working in the same write that changes the address, and the record of
  # having pinged them goes with it, so that the new contact is pinged if a
  # delivery is pending. A pause the previous contact already granted is
  # dropped too, except one that is holding back a pending delivery: that
  # one runs its course, so that editing the contact can never start a
  # delivery.
  #
  # This record may have been loaded before a ping or a confirmation that
  # has been stored since. The columns are therefore written whatever this
  # copy holds (a column that looks unchanged would be left out of the
  # UPDATE), and the pause is read again from the database.
  def withdraw_authority
    withdrawn = %i[token_digest token_expires_at last_pinged_at last_confirmed_at]
    withdrawn << :paused_until unless stored_pause_holds_a_delivery?

    withdrawn.each do |attribute|
      attribute_will_change!(attribute)
      self[attribute] = nil
    end
  end

  # Whether the pause as stored holds a pending delivery (see
  # `holds_delivery?`). Dropping it then would let the next run deliver at
  # once. Locked for databases that lock rows: a confirmation being stored
  # must not be read past and then overwritten.
  def stored_pause_holds_a_delivery?
    paused_until, last_pinged_at = self.class.uncached do
      self.class.where(id: id).lock.pick(:paused_until, :last_pinged_at)
    end
    return false if paused_until.blank? || !delivery_pending?

    pause_holds_delivery?(paused_until, last_pinged_at)
  end

  def pause_holds_delivery?(paused_until, last_pinged_at, now: Time.current)
    return false if paused_until.blank?

    paused_until > now || last_pinged_at.nil? || last_pinged_at < paused_until
  end

  def pause_duration_days_range
    validate_days_range(
      value: pause_duration_hours,
      min_hours: AppConfig.trusted_contact_min_pause_duration_hours,
      max_hours: AppConfig.trusted_contact_max_pause_duration_hours,
      attribute: :pause_duration_days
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

  def self.digest(raw_token)
    Digest::SHA256.hexdigest(raw_token)
  end
end
