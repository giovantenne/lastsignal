# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261207100000_withdraw_trusted_contact_links_outside_cooldown")

RSpec.describe WithdrawTrustedContactLinksOutsideCooldown do
  def contact_of(user)
    create(:trusted_contact, user: user, paused_until: 30.days.from_now, last_pinged_at: 1.day.ago).tap(&:generate_token!)
  end

  it "clears links and pauses left from cycles that are over, and nothing on accounts in cooldown" do
    over = [ create(:user), create(:user, :in_grace), create(:user, :paused), create(:user, :delivered) ].map { |user| contact_of(user) }
    pending_delivery = contact_of(create(:user, :in_cooldown))

    ActiveRecord::Migration.suppress_messages { described_class.new.up }

    over.each do |contact|
      expect(contact.reload).to have_attributes(token_digest: nil, token_expires_at: nil, paused_until: nil)
      expect(contact.last_pinged_at).to be_present
    end
    expect(pending_delivery.reload.token_digest).to be_present
    expect(pending_delivery.pause_active?).to be(true)
  end
end
