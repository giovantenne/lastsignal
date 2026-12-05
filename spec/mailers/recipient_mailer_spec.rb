# frozen_string_literal: true

require "rails_helper"

RSpec.describe RecipientMailer, type: :mailer do
  describe "#invite" do
    let(:user) { create(:user, email: "sender@example.com") }
    let(:recipient) { create(:recipient, user: user, email: "recipient@example.com", name: "John Doe") }
    let(:raw_token) { SecureRandom.urlsafe_base64(32) }
    let(:mail) { described_class.invite(recipient, raw_token) }

    it "sends to recipient email" do
      expect(mail.to).to eq([ "recipient@example.com" ])
    end

    it "includes sender email in subject" do
      expect(mail.subject).to include("sender@example.com")
    end

    it "includes invite URL with token" do
      expect(mail.body.encoded).to include(raw_token)
    end

    # The recipient types the passphrase on this site more than once (to open
    # messages, and once to update an older key), so the promise is about
    # sending it, and names the site.
    it "says where the passphrase is typed and that it is never sent" do
      site_address = Rails.application.routes.url_helpers.root_url(**ActionMailer::Base.default_url_options).chomp("/")

      [ mail.html_part, mail.text_part ].each do |part|
        body = part.decoded.squish
        expect(body).to include("will never ask you to send your passphrase to anyone")
        expect(body).to include(site_address)
        expect(body).not_to include("never ask you for your passphrase")
      end
    end

    it "includes expiration info" do
      expect(mail.body.encoded).to include(AppConfig.invite_token_ttl_days.to_s)
    end
  end

  describe "#key_update_request" do
    let(:user) { create(:user, email: "sender@example.com") }
    let(:recipient) { create(:recipient, :accepted, user: user, email: "recipient@example.com", key_version: 1) }
    let(:raw_token) { SecureRandom.urlsafe_base64(32) }
    let(:mail) { described_class.key_update_request(recipient, raw_token) }

    it "goes to the recipient and names the sender" do
      expect(mail.to).to eq([ "recipient@example.com" ])
      expect(mail.subject).to eq("sender@example.com asks you to update your encryption key on #{AppConfig.smtp_from_name}")
    end

    it "shows the link as text in the HTML part, not only behind a button" do
      expect(mail.html_part.decoded).to match(%r{<code>[^<]*/key_update/#{Regexp.escape(raw_token)}</code>})
    end

    it "carries the link, its expiry and the site it opens, in both parts" do
      [ mail.html_part, mail.text_part ].each do |part|
        body = part.decoded
        expect(body).to include("/key_update/#{raw_token}")
        expect(body).to include("expires in #{AppConfig.key_update_token_ttl_days} days")
        expect(body).to include("sender@example.com")
        expect(body).to include(Rails.application.routes.url_helpers.root_url(**ActionMailer::Base.default_url_options).chomp("/"))
        expect(body.squish).to include("will never ask you to send your passphrase by email or to anyone")
        expect(body.squish).to include("whose address starts with")
        expect(body.squish).to include("This is done once")
        expect(body.squish).to include("Your passphrase stays the same")
      end
    end
  end

  describe "privacy policy link" do
    let(:user) { create(:user, email: "sender@example.com") }
    let(:recipient) { create(:recipient, user: user, email: "recipient@example.com") }
    let(:mail) { described_class.invite(recipient, SecureRandom.urlsafe_base64(32)) }

    it "is omitted when PRIVACY_POLICY_URL is unset" do
      allow(ENV).to receive(:[]).and_call_original
      allow(ENV).to receive(:[]).with("PRIVACY_POLICY_URL").and_return(nil)
      expect(mail.body.encoded).not_to include("Privacy policy")
    end

    it "is included when PRIVACY_POLICY_URL is an http(s) URL" do
      allow(ENV).to receive(:[]).and_call_original
      allow(ENV).to receive(:[]).with("PRIVACY_POLICY_URL").and_return("https://example.com/privacy")
      expect(mail.body.encoded).to include("https://example.com/privacy")
    end

    it "ignores other schemes" do
      allow(ENV).to receive(:[]).and_call_original
      allow(ENV).to receive(:[]).with("PRIVACY_POLICY_URL").and_return("javascript:alert(1)")
      expect(mail.body.encoded).not_to include("Privacy policy")
    end
  end

  describe "#delivery" do
    let(:user) { create(:user, email: "sender@example.com") }
    let(:recipient) { create(:recipient, :accepted, user: user, email: "recipient@example.com") }
    let(:raw_token) { SecureRandom.urlsafe_base64(32) }

    context "with single message" do
      let(:mail) { described_class.delivery(recipient, raw_token, 1) }

      it "sends to recipient email" do
        expect(mail.to).to eq([ "recipient@example.com" ])
      end

      it "has singular subject" do
        expect(mail.subject).to include("1 message")
        expect(mail.subject).not_to include("messages")
      end

      it "includes delivery URL with token" do
        expect(mail.body.encoded).to include(raw_token)
      end
    end

    context "with multiple messages" do
      let(:mail) { described_class.delivery(recipient, raw_token, 3) }

      it "has plural subject" do
        expect(mail.subject).to include("3 messages")
      end
    end
  end

  describe "#accepted_notice" do
    let(:user) { create(:user, email: "sender@example.com") }
    let(:recipient) { create(:recipient, :accepted, user: user, email: "recipient@example.com", name: "John Doe") }
    let(:mail) { described_class.accepted_notice(recipient) }

    it "sends to sender email" do
      expect(mail.to).to eq([ "sender@example.com" ])
    end

    it "includes recipient name in subject" do
      expect(mail.subject).to include("John Doe")
    end

    it "includes login URL" do
      expect(mail.body.encoded).to include("login")
    end

    it "includes accepted timestamp" do
      expect(mail.body.encoded).to include("Accepted at")
    end
  end
end
