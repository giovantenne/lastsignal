# frozen_string_literal: true

# A trusted contact's link and pause now end with the cycle they were issued
# in, and the link is accepted only while a delivery is pending. Rows written
# before that still hold links and pauses from cycles that are over: this
# clears them, as the owner's next check-in would.
#
# Accounts in cooldown are left alone. Their contact may be about to use the
# link, or have paused the delivery, and neither can be told apart here from
# a link left with a contact who was replaced.
class WithdrawTrustedContactLinksOutsideCooldown < ActiveRecord::Migration[8.1]
  def up
    execute <<~SQL.squish
      UPDATE trusted_contacts
      SET token_digest = NULL, token_expires_at = NULL, paused_until = NULL
      WHERE user_id NOT IN (SELECT id FROM users WHERE state = 'cooldown')
    SQL
  end

  def down
    # Nothing to restore: the links and pauses cleared were of no use.
  end
end
