# frozen_string_literal: true

# The final warning tells the owner when the delivery will happen: one
# attempt interval later. Earlier versions let that date move while the
# account stayed in cooldown (a shorter attempt interval, more reminders, a
# trusted contact removed while its pause held the delivery), so an account
# that is in cooldown at the upgrade may be due before the date its owner
# was told. What was told cannot be read back with certainty: the email
# worked the date out when it was rendered, and the audit entry of the
# warning may be missing.
#
# This clears the delivery clock of the accounts where that may have
# happened, and leaves their settings as they are. A cooldown without a
# clock is not delivered: the periodic job sends its final warning again and
# starts the clock with it (ProcessCheckinsJob#process_cooldowns_without_clock),
# so the owner is told a date and gets the whole interval before it, and a
# trusted contact's pause still holds the delivery.
#
# An account in cooldown is one of them when
# - its row was saved after the final warning: what the owner does in the
#   app saves it (a setting changed, a new recovery code or keep-alive
#   token), and nothing the periodic job, a trusted contact or a recipient
#   does to an account in cooldown does; or
# - its clock is older than its final warning: reminders were added, and
#   the warning that followed them kept the clock of the first one; or
# - it has no record of a final warning at all; or
# - the audit log shows a change to the settings or the removal of the
#   trusted contact since the final warning (1.2.0 and later log both); or
# - the audit log shows a pause granted by a trusted contact that was
#   granted after the final warning or reached past it, and no pause is
#   stored any more: the contact who held the delivery may have been
#   removed. Removing the contact saves no account row and was not logged
#   before 1.2.0, so the entry of the pause, which every version writes, is
#   the only trace. The log keeps a year; an account whose entry is not
#   there is not found.
#
# These signs say that the date may have moved, not that it did. A new
# recovery code saves the account row too, and a pause from an earlier cycle
# that 1.2.1 cleared at the owner's check-in looks like one that was
# dropped. Such an account gets a second final warning and waits up to one
# attempt interval longer; one left out could be delivered early.
#
# The other accounts in cooldown are delivered on the date they were told.
# Written to run once, at the upgrade.
class AnnounceAgainDeliveriesWhoseDateMayHaveMoved < ActiveRecord::Migration[8.1]
  class User < ActiveRecord::Base
    self.table_name = "users"
  end

  class TrustedContact < ActiveRecord::Base
    self.table_name = "trusted_contacts"
  end

  class AuditLog < ActiveRecord::Base
    self.table_name = "audit_logs"
  end

  PAUSE_ACTIONS = %w[trusted_contact_pause_set trusted_contact_confirmed].freeze

  def up
    execute <<~SQL.squish
      UPDATE users
      SET cooldown_warning_sent_at = NULL
      WHERE state = 'cooldown'
        AND cooldown_warning_sent_at IS NOT NULL
        AND (
          last_checkin_attempt_at IS NULL
          OR updated_at > last_checkin_attempt_at
          OR cooldown_warning_sent_at < last_checkin_attempt_at
          OR EXISTS (
            SELECT 1 FROM audit_logs
            WHERE audit_logs.user_id = users.id
              AND audit_logs.action IN ('account_updated', 'trusted_contact_removed')
              AND audit_logs.created_at > users.last_checkin_attempt_at
          )
        )
    SQL

    clear_clocks_where_a_pause_was_dropped
  end

  def down
    # Nothing to restore: the clocks cleared could deliver before the date
    # the owner was told, and the periodic job starts them again.
  end

  private

  # In Ruby, not in SQL: the end of the pause is in the entry's JSON.
  def clear_clocks_where_a_pause_was_dropped
    User.where(state: "cooldown").where.not(cooldown_warning_sent_at: nil).find_each do |user|
      next if TrustedContact.where(user_id: user.id).where.not(paused_until: nil).exists?
      next unless pause_since?(user.id, user.last_checkin_attempt_at)

      user.update_columns(cooldown_warning_sent_at: nil)
    end
  end

  # A pause granted after the final warning, or one granted before it that
  # was still to run then: until 1.2.1 a pause outlived the owner's check-in
  # and could hold the delivery of a later cycle.
  def pause_since?(user_id, final_warning_at)
    AuditLog.where(user_id: user_id, action: PAUSE_ACTIONS).find_each.any? do |entry|
      entry.created_at > final_warning_at || paused_until_in(entry)&.>(final_warning_at)
    end
  end

  def paused_until_in(entry)
    value = entry.metadata["paused_until"] if entry.metadata.is_a?(Hash)
    Time.iso8601(value) if value.is_a?(String)
  rescue ArgumentError
    nil
  end
end
