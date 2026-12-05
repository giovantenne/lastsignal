# frozen_string_literal: true

# One-time link that lets a recipient with an older key move to the current
# key version. Stored as a digest, like the invite token.
class AddKeyUpdateTokenToRecipients < ActiveRecord::Migration[8.0]
  def change
    add_column :recipients, :key_update_token_digest, :string
    add_column :recipients, :key_update_sent_at, :datetime
    add_column :recipients, :key_update_expires_at, :datetime

    add_index :recipients, :key_update_token_digest, unique: true
  end
end
