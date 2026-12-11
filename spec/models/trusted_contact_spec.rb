# frozen_string_literal: true

require "rails_helper"

RSpec.describe TrustedContact, type: :model do
  describe "validations" do
    it "takes a name of 100 characters at most, and an address of 254" do
      expect(build(:trusted_contact, name: "n" * 100)).to be_valid
      expect(build(:trusted_contact, name: "n" * 101)).not_to be_valid
      expect(build(:trusted_contact, email: "#{'a' * 64}@#{([ 'b' * 63 ] * 3).join('.')}.com")).not_to be_valid
      expect(build(:trusted_contact, email: "#{'a' * 64}@#{([ 'b' * 63 ] * 2).join('.')}.#{'c' * 57}.com")).to be_valid
    end

    # Rows saved before the limits: the periodic job saves the contact when it
    # pings it, and the contact saves it when confirming.
    it "keeps working with a name or an address saved before the limits" do
      contact = create(:trusted_contact)
      contact.update_columns(name: "n" * 300, email: "#{'a' * 64}@#{([ 'b' * 63 ] * 3).join('.')}.com")

      expect(contact.reload).to be_valid
      expect { contact.generate_token! }.not_to raise_error
      expect(contact.update(name: "n" * 301)).to be(false)
    end
  end

  describe ".find_by_token" do
    let(:contact) { create(:trusted_contact) }

    it "returns contact for valid token" do
      raw_token = contact.generate_token!

      expect(described_class.find_by_token(raw_token)).to eq(contact)
    end

    it "returns nil for expired token" do
      raw_token = contact.generate_token!

      travel_to(AppConfig.trusted_contact_token_ttl_hours.hours.from_now + 1.hour) do
        expect(described_class.find_by_token(raw_token)).to be_nil
      end
    end
  end

  describe "#confirm!" do
    let(:contact) { create(:trusted_contact) }

    it "sets paused_until and clears token" do
      contact.generate_token!

      expect {
        contact.confirm!
      }.to change(contact, :paused_until).and change(contact, :last_confirmed_at)

      expect(contact.token_digest).to be_nil
      expect(contact.token_expires_at).to be_nil
    end
  end

  describe "#holds_delivery?" do
    let(:contact) { create(:trusted_contact) }

    it "is false without a pause" do
      contact.update!(paused_until: nil, last_pinged_at: 1.day.ago)

      expect(contact.holds_delivery?).to be(false)
    end

    it "is true while the pause lasts" do
      contact.update!(paused_until: 1.hour.from_now, last_pinged_at: 2.days.ago)

      expect(contact.holds_delivery?).to be(true)
    end

    it "is true after the pause, until the contact has been pinged again" do
      contact.update!(paused_until: 1.hour.ago, last_pinged_at: 2.days.ago)
      expect(contact.holds_delivery?).to be(true)

      contact.update!(last_pinged_at: nil)
      expect(contact.holds_delivery?).to be(true)
    end

    it "is false once the contact has been pinged after the pause" do
      contact.update!(paused_until: 1.hour.ago, last_pinged_at: 1.minute.ago)

      expect(contact.holds_delivery?).to be(false)
    end
  end

  describe "#delivery_pending?" do
    it "is true only while the account is in cooldown" do
      pending_states = %i[active in_grace in_cooldown paused delivered].select do |state|
        user = state == :active ? create(:user) : create(:user, state)
        create(:trusted_contact, user: user).delivery_pending?
      end

      expect(pending_states).to eq([ :in_cooldown ])
    end

    it "reads the state stored now, not the one loaded earlier" do
      user = create(:user, :in_cooldown)
      contact = create(:trusted_contact, user: user)
      contact.user.state # loaded while in cooldown

      User.find(user.id).confirm_checkin!

      expect(contact.delivery_pending?).to be(false)
    end
  end

  describe "changing the address" do
    let(:user) { create(:user) }
    let(:contact) { create(:trusted_contact, user: user, email: "former@example.com") }
    let!(:former_link) { contact.generate_token! }

    before do
      contact.update!(last_pinged_at: 1.hour.ago, last_confirmed_at: 2.days.ago, paused_until: 5.days.from_now)
    end

    it "withdraws the link sent to the former address" do
      contact.update!(email: "replacement@example.com")

      expect(contact.reload).to have_attributes(token_digest: nil, token_expires_at: nil)
      expect(described_class.find_by_token(former_link)).to be_nil
    end

    it "forgets that the former contact was pinged and had confirmed" do
      contact.update!(email: "replacement@example.com")

      expect(contact.reload).to have_attributes(last_pinged_at: nil, last_confirmed_at: nil)
    end

    it "drops a pause the former contact had granted" do
      contact.update!(email: "replacement@example.com")

      expect(contact.reload.paused_until).to be_nil
    end

    it "keeps that pause while a delivery is pending, so that the edit cannot start the delivery" do
      user.update_columns(state: "cooldown", cooldown_warning_sent_at: 10.days.ago)

      contact.update!(email: "replacement@example.com")

      expect(contact.reload).to have_attributes(token_digest: nil, last_pinged_at: nil)
      expect(contact.pause_active?).to be(true)
    end

    it "drops a pause that has run out, even while a delivery is pending" do
      user.update_columns(state: "cooldown", cooldown_warning_sent_at: 10.days.ago)
      contact.update_columns(paused_until: 1.day.ago)

      contact.update!(email: "replacement@example.com")

      expect(contact.reload.paused_until).to be_nil
    end

    # The request that changes the address may have loaded the contact before
    # a ping or a confirmation that was stored in the meantime.
    context "through a copy loaded before the link was issued" do
      let(:user) { create(:user, :in_cooldown) }
      let(:contact) { create(:trusted_contact, user: user, email: "former@example.com") }
      let!(:former_link) { nil }

      before { contact.update_columns(last_pinged_at: nil, last_confirmed_at: nil, paused_until: nil) }

      it "still withdraws the link and the record of the ping" do
        loaded_earlier = described_class.find(contact.id)
        link = contact.generate_token!
        contact.update!(last_pinged_at: Time.current)

        loaded_earlier.update!(email: "replacement@example.com")

        expect(described_class.find_by_token(link)).to be_nil
        expect(contact.reload).to have_attributes(email: "replacement@example.com", token_digest: nil,
                                                  token_expires_at: nil, last_pinged_at: nil)
      end

      it "still keeps a pause granted in the meantime that is holding back the delivery" do
        loaded_earlier = described_class.find(contact.id)
        contact.generate_token!
        contact.confirm!

        loaded_earlier.update!(email: "replacement@example.com")

        expect(contact.reload.pause_active?).to be(true)
        expect(contact.last_confirmed_at).to be_nil
      end

      it "still drops a pause granted in the meantime when no delivery is pending" do
        loaded_earlier = described_class.find(contact.id)
        contact.confirm!
        user.update_columns(state: "paused")

        loaded_earlier.update!(email: "replacement@example.com")

        expect(contact.reload.paused_until).to be_nil
      end
    end

    it "does not withdraw anything when the new address is not saved" do
      contact.email = "replacement@example.com"
      contact.pause_duration_hours = 1 # below the minimum: the record is not saved

      expect(contact.save).to be(false)
      expect(described_class.find_by_token(former_link)).to eq(contact)
      expect(described_class.find(contact.id)).to have_attributes(email: "former@example.com", paused_until: be_present)
    end

    it "leaves everything in place when the address is the same one written differently" do
      expect {
        contact.update!(email: "  Former@Example.COM ")
      }.not_to change { contact.reload.attributes.slice("token_digest", "token_expires_at", "last_pinged_at", "last_confirmed_at", "paused_until") }

      expect(described_class.find_by_token(former_link)).to eq(contact)
    end

    it "leaves everything in place when only the name or the pause length changes" do
      expect {
        contact.update!(name: "Another Name", pause_duration_hours: 240)
      }.not_to change { contact.reload.attributes.slice("token_digest", "token_expires_at", "last_pinged_at", "last_confirmed_at", "paused_until") }
    end

    it "accepts a link issued to the new address, and not the former one" do
      contact.update!(email: "replacement@example.com")
      new_link = contact.generate_token!

      expect(described_class.find_by_token(new_link)).to eq(contact)
      expect(described_class.find_by_token(former_link)).to be_nil
    end
  end

  describe ".end_cycle_for" do
    it "withdraws the link and the pause of that user's contact only" do
      contact = create(:trusted_contact, paused_until: 3.days.from_now, last_pinged_at: 1.day.ago)
      link = contact.generate_token!
      other = create(:trusted_contact, paused_until: 3.days.from_now)
      other_link = other.generate_token!

      described_class.end_cycle_for(contact.user)

      expect(contact.reload).to have_attributes(token_digest: nil, token_expires_at: nil, paused_until: nil)
      expect(contact.last_pinged_at).to be_present
      expect(described_class.find_by_token(link)).to be_nil
      expect(described_class.find_by_token(other_link)).to eq(other)
      expect(other.reload.pause_active?).to be(true)
    end
  end

  describe "pause tracking" do
    let(:contact) { create(:trusted_contact) }

    it "marks pause active when paused_until in future" do
      contact.update!(paused_until: 2.hours.from_now)

      expect(contact.pause_active?).to be(true)
    end

    it "marks pause inactive when paused_until elapsed" do
      contact.update!(paused_until: 2.hours.ago)

      expect(contact.pause_active?).to be(false)
    end
  end
end
