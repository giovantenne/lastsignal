# frozen_string_literal: true

class ProcessCheckinsJob < ApplicationJob
  queue_as :default

  def perform
    Rails.logger.info "[ProcessCheckinsJob] Starting check-in processing"

    # Track users who received an email this iteration (one email per user per run)
    @processed_user_ids = Set.new

    process_initial_attempts
    process_followup_attempts
    process_cooldowns_without_clock
    process_trusted_contact_pings
    process_missed_deliveries
    process_delivery

    Rails.logger.info "[ProcessCheckinsJob] Completed check-in processing"
  end

  private

  def process_initial_attempts
    users = User.with_active_messages.needing_initial_attempt

    users.find_each do |user|
      with_user_lock(user) do
        next if @processed_user_ids.include?(user.id)
        next unless user.active?
        next unless user.has_active_messages?
        next if user.next_checkin_at.nil?
        next unless user.next_checkin_at <= Time.current
        next if user.checkin_attempts_sent.to_i.positive?

        send_attempt(user)
        @processed_user_ids.add(user.id)
      end
    end
  end

  def process_followup_attempts
    users = User.with_active_messages.needing_followup_attempt

    users.find_each do |user|
      with_user_lock(user) do
        next if @processed_user_ids.include?(user.id)
        next unless user.active? || user.grace? || user.cooldown?
        next unless user.has_active_messages?
        next if user.next_attempt_due_at.nil? || user.next_attempt_due_at > Time.current

        # After the final warning comes the delivery, not another reminder.
        # An account that has had every reminder its setting asks for and is
        # not in cooldown (the setting was lowered after they were sent)
        # still gets its final warning: skipped here, it would stay where it
        # is for good, with no reminder and no delivery.
        next if user.cooldown? && user.checkin_attempts_sent.to_i >= user.effective_checkin_attempts

        send_attempt(user)
        @processed_user_ids.add(user.id)
      end
    end
  end

  # A cooldown with no delivery clock has no date that its owner was told
  # and that still holds. The upgrade to 1.2.2 leaves accounts so when an
  # earlier version may have let their date move (see the migration
  # AnnounceAgainDeliveriesWhoseDateMayHaveMoved). Such an account is not
  # delivered as it is: it gets its final warning again, the clock starts
  # with it, and the delivery follows one attempt interval later, unless a
  # trusted contact's pause holds it for longer. If reminders are still to
  # be sent, those come first and the last of them is the final warning.
  def process_cooldowns_without_clock
    users = User.with_active_messages.where(state: :cooldown, cooldown_warning_sent_at: nil)

    users.find_each do |user|
      with_user_lock(user) do
        next if @processed_user_ids.include?(user.id)
        next unless user.cooldown? && user.cooldown_warning_sent_at.nil?
        next unless user.has_active_messages?

        # Reminders still to be sent are left to the follow-up step, which
        # sends each when it is due. It goes by the time of the last one, so
        # with no such time on record the next is sent here.
        reminders_left = user.checkin_attempts_sent.to_i < user.effective_checkin_attempts
        next if reminders_left && user.last_checkin_attempt_at.present?

        send_attempt(user)
        @processed_user_ids.add(user.id)
      end
    end
  end

  # A delivered account whose recipients have no link means the delivery job
  # did not do its work: it was lost, or the server stopped between deciding
  # the delivery and handing the job to the queue. Start it again. The job
  # skips recipients who already have a link, so this cannot send twice. The
  # wait leaves a delivery that was just decided the time to run.
  MISSED_DELIVERY_AFTER = 10.minutes

  def process_missed_deliveries
    User.delivered.where(delivered_at: ..MISSED_DELIVERY_AFTER.ago).find_each do |user|
      next unless user.recipients_awaiting_delivery.exists?

      Rails.logger.warn "[ProcessCheckinsJob] User #{user.id} is delivered but has recipients without a link, delivering again"

      DeliverMessagesJob.perform_later(user.id)
    end
  end

  def process_delivery
    users = User.with_active_messages.needing_delivery

    users.find_each do |user|
      with_user_lock(user) do
        next if @processed_user_ids.include?(user.id)
        next unless user.cooldown?
        next unless user.has_active_messages?
        next if user.delivery_due_at.nil? || user.delivery_due_at > Time.current

        # Also a pause that has ended, until the contact is pinged again:
        # one that ends between the ping step of this run and this step
        # would otherwise deliver on a clock that has not been restarted.
        if user.trusted_contact_holds_delivery?
          Rails.logger.info "[ProcessCheckinsJob] User #{user.id} delivery blocked by trusted contact pause"
          next
        end

        Rails.logger.info "[ProcessCheckinsJob] User #{user.id} delivery due, triggering delivery"

        user.mark_delivered!

        DeliverMessagesJob.perform_later(user.id)

        next if user.delivery_notice_sent_at.present?

        # Get emails of recipients who have keys and at least one message from this user
        recipient_ids_with_messages = user.messages.joins(:message_recipients)
                                          .pluck("message_recipients.recipient_id")
                                          .uniq

        recipients = user.recipients.with_keys
                         .where(id: recipient_ids_with_messages)
                         .pluck(:email)

        CheckinMailer.delivery_notice(user, recipients).deliver_later

        user.update_column(:delivery_notice_sent_at, Time.current)

        safe_audit_log(
          action: "delivery_notice_sent",
          user: user,
          actor_type: "system",
          metadata: { delivered_at: user.delivered_at&.iso8601, recipients_count: recipients.size }
        )

        safe_audit_log(
          action: "state_to_delivered",
          user: user,
          actor_type: "system",
          metadata: { delivered_at: user.delivered_at&.iso8601 }
        )
      end
    end
  end

  def process_trusted_contact_pings
    contacts = TrustedContact.joins(:user)
      .merge(User.with_active_messages)
      .where(users: { state: "cooldown" })

    contacts.find_each do |contact|
      with_contact_lock(contact) do
        user = contact.user
        next unless user.has_active_messages?
        next if contact.pause_active?
        next if user.cooldown_warning_sent_at.nil?

        # Ping if never pinged, or if pinged before the current cooldown started
        should_ping = contact.last_pinged_at.nil? || contact.last_pinged_at < user.cooldown_warning_sent_at

        # Also ping if a previous pause just expired (paused_until is in the past and we haven't pinged since)
        pause_just_expired = contact.paused_until.present? &&
                             contact.paused_until <= Time.current &&
                             (contact.last_pinged_at.nil? || contact.last_pinged_at < contact.paused_until)

        should_ping ||= pause_just_expired

        next unless should_ping

        send_trusted_contact_ping(contact)

        # The delivery clock restarts at the instant of the ping, not a
        # moment later: a clock later than the ping would make the ping look
        # older than the cooldown, and the next run would ping again and
        # replace the link that was just sent.
        user.update_column(:cooldown_warning_sent_at, contact.last_pinged_at) if pause_just_expired
      end
    end
  end

  def send_attempt(user)
    # Never past the total: after a setting lowered below the reminders
    # already sent, the next one is the final warning.
    attempt_total = user.effective_checkin_attempts
    previous_attempts = user.checkin_attempts_sent.to_i
    attempt_number = [ previous_attempts + 1, attempt_total ].min
    now = Time.current
    entering_cooldown = attempt_number >= attempt_total

    # State transitions:
    # - First reminder (attempt 1): stays in active
    # - Second reminder (attempt 2+): moves to grace
    # - Final reminder (attempt = total): moves to cooldown
    new_state = if attempt_number >= attempt_total
                  :cooldown
    elsif attempt_number == 1
                  :active
    else
                  :grace
    end

    # The delivery clock starts with the final warning, each time there is
    # one. An owner who raises the number of reminders during cooldown gets
    # more reminders and then a new final warning; the clock of the first
    # one, kept, would deliver on the run after it.
    user.update_columns(
      state: new_state,
      last_checkin_attempt_at: now,
      checkin_attempts_sent: attempt_number,
      cooldown_warning_sent_at: (entering_cooldown ? now : user.cooldown_warning_sent_at)
    )

    # Each email is given the time it tells, which it must not read back
    # from the account when it is rendered (see CheckinMailer).
    #
    # Handed to the queue inside the account's transaction, on purpose. If
    # the queue refuses the email, the transaction rolls back and the next
    # run tries again, so the delivery clock never starts on a warning that
    # was not queued. The price is the opposite case: if the transaction
    # fails after the queue has taken the email, the owner gets a warning
    # for a step that was not stored, and another one from the next run.
    raw_token = generate_checkin_token(user)
    if attempt_number >= attempt_total
      CheckinMailer.cooldown_warning(
        user, raw_token, attempt_number:, attempt_total:, delivery_due_at: user.delivery_due_at
      ).deliver_later
    elsif attempt_number == 1
      CheckinMailer.reminder(
        user, raw_token, attempt_number:, attempt_total:, next_attempt_at: user.next_attempt_due_at
      ).deliver_later
    else
      CheckinMailer.grace_period_warning(
        user, raw_token, attempt_number:, attempt_total:, next_attempt_at: user.next_attempt_due_at
      ).deliver_later
    end

    log_attempt_audit(user, attempt_number:, attempt_total:)

    if entering_cooldown
      contact = user.trusted_contact
      send_trusted_contact_ping(contact) if contact.present? && !contact.pause_active?
    end
  end

  def log_attempt_audit(user, attempt_number:, attempt_total:)
    if attempt_number == 1
      # First reminder: stays in active state
      safe_audit_log(
        action: "checkin_reminder_sent",
        user: user,
        actor_type: "system",
        metadata: { next_checkin_at: user.next_checkin_at&.iso8601 }
      )
    elsif attempt_number == 2
      # Second reminder: transitions to grace
      safe_audit_log(
        action: "grace_warning_sent",
        user: user,
        actor_type: "system",
        metadata: { attempt_number: attempt_number }
      )

      safe_audit_log(
        action: "state_to_grace",
        user: user,
        actor_type: "system",
        metadata: { attempt_number: attempt_number }
      )
    elsif attempt_number < attempt_total
      safe_audit_log(
        action: "grace_warning_sent",
        user: user,
        actor_type: "system",
        metadata: { attempt_number: attempt_number }
      )
    else
      safe_audit_log(
        action: "cooldown_warning_sent",
        user: user,
        actor_type: "system",
        metadata: { delivery_due_at: user.delivery_due_at&.iso8601, attempt_number: attempt_number }
      )

      safe_audit_log(
        action: "state_to_cooldown",
        user: user,
        actor_type: "system",
        metadata: { attempt_number: attempt_number }
      )
    end
  end

  def send_trusted_contact_ping(contact)
    raw_token = contact.generate_token!

    TrustedContactMailer.ping(contact, raw_token).deliver_later
    TrustedContactMailer.ping_notice(contact.user, contact).deliver_later

    contact.update!(last_pinged_at: Time.current)

    safe_audit_log(
      action: "trusted_contact_ping_sent",
      user: contact.user,
      actor_type: "system",
      metadata: { trusted_contact_id: contact.id, pinged_at: contact.last_pinged_at&.iso8601 }
    )

    safe_audit_log(
      action: "trusted_contact_ping_notice_sent",
      user: contact.user,
      actor_type: "system",
      metadata: { trusted_contact_id: contact.id }
    )
  end

  def generate_checkin_token(user)
    raw_token = SecureRandom.urlsafe_base64(32)
    token_digest = Digest::SHA256.hexdigest(raw_token)

    user.update_columns(checkin_token_digest: token_digest)

    raw_token
  end

  def with_user_lock(user)
    User.transaction do
      user.lock!
      yield
    end
  end

  def with_contact_lock(contact)
    TrustedContact.transaction do
      contact.lock!
      yield
    end
  end

  def safe_audit_log(**args)
    AuditLog.log(**args)
  rescue StandardError => e
    Rails.logger.error("[ProcessCheckinsJob] AuditLog failed: #{e.class}: #{e.message}")
  end
end
