# frozen_string_literal: true

# Wrong passphrases tried on the current key update link. The server is the
# one that tells a wrong passphrase apart, so guesses are online and a link
# takes only a few (Recipient::KEY_UPDATE_MAX_FAILED_ATTEMPTS); a new link
# starts again from zero.
class AddKeyUpdateFailedAttemptsToRecipients < ActiveRecord::Migration[8.1]
  def change
    add_column :recipients, :key_update_failed_attempts, :integer, null: false, default: 0
  end
end
