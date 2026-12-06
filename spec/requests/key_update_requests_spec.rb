# frozen_string_literal: true

require "rails_helper"

# The author's side of moving a recipient to the current key version: seeing
# who still has an older key and asking them, by email, to update it.
RSpec.describe "Asking recipients to update their key", type: :request do
  let(:user) { create(:user, recovery_code_viewed_at: Time.current) }
  let!(:outdated) { create(:recipient, :accepted, user: user, key_version: 1, name: "Olga Old") }
  let!(:current) { create(:recipient, :accepted, user: user, name: "Nina New") }
  let!(:invited) { create(:recipient, user: user, name: "Ivo Invited") }

  before { sign_in_as(user) }

  def document
    Nokogiri::HTML.parse(response.body)
  end

  def key_update_forms
    document.css("form[action$='/request_key_update']")
  end

  describe "POST /recipients/:id/request_key_update" do
    it "emails the recipient a one-time link" do
      expect {
        post request_key_update_recipient_path(outdated)
      }.to have_enqueued_mail(RecipientMailer, :key_update_request).with(outdated, String)

      expect(response).to redirect_to(recipients_path)
      expect(flash[:notice]).to eq(
        "We emailed #{outdated.email} a link to update their key. It expires in #{AppConfig.key_update_token_ttl_days} days."
      )
      outdated.reload
      expect(outdated.key_update_token_digest).to be_present
      expect(outdated.key_update_valid?).to be(true)
      expect(AuditLog.for_action("recipient_key_update_requested").sole)
        .to have_attributes(user_id: user.id, metadata: { "recipient_id" => outdated.id })
    end

    it "sends the token whose digest it stores, and replaces the previous link when asked again" do
      tokens = []
      allow(RecipientMailer).to receive(:key_update_request).and_wrap_original do |original, recipient, raw_token|
        tokens << raw_token
        original.call(recipient, raw_token)
      end

      post request_key_update_recipient_path(outdated)
      travel(RecipientsController::SEND_COOLDOWN + 1.second) { post request_key_update_recipient_path(outdated) }

      expect(tokens.uniq.size).to eq(2)
      expect(Recipient.find_by_key_update_token(tokens.first)).to be_nil
      expect(Recipient.find_by_key_update_token(tokens.last)).to eq(outdated)
    end

    # Each new link replaces the one the recipient may be about to use.
    it "does not send another link while the previous one is less than 10 minutes old" do
      post request_key_update_recipient_path(outdated)
      link = outdated.reload.slice(:key_update_token_digest, :key_update_sent_at, :key_update_expires_at)

      travel 4.minutes do
        expect {
          25.times { post request_key_update_recipient_path(outdated), headers: { "HTTP_REFERER" => recipient_url(outdated) } }
        }.not_to have_enqueued_mail
      end

      expect(response).to redirect_to(recipient_url(outdated))
      expect(flash[:alert]).to eq(
        "A key update link was sent to #{outdated.email} 4 minutes ago. You can ask again in a few minutes."
      )
      expect(flash[:notice]).to be_nil
      expect(outdated.reload.slice(:key_update_token_digest, :key_update_sent_at, :key_update_expires_at)).to eq(link)
      expect(AuditLog.for_action("recipient_key_update_requested").count).to eq(1)
    end

    it "sends another link once 10 minutes have passed" do
      post request_key_update_recipient_path(outdated)

      travel 10.minutes + 1.second do
        expect {
          post request_key_update_recipient_path(outdated)
        }.to have_enqueued_mail(RecipientMailer, :key_update_request).once
      end
      expect(flash[:alert]).to be_nil
    end

    # A row stored before a validation existed, or before it was tightened.
    it "asks a recipient whose stored row today's validations would refuse" do
      outdated.update_columns(passphrase_hint: "x" * 281)

      expect {
        post request_key_update_recipient_path(outdated)
      }.to have_enqueued_mail(RecipientMailer, :key_update_request).with(outdated, String)

      expect(response).to redirect_to(recipients_path)
      expect(outdated.reload.key_update_valid?).to be(true)
    end

    it "returns to the page it was asked from" do
      post request_key_update_recipient_path(outdated), headers: { "HTTP_REFERER" => recipient_url(outdated) }

      expect(response).to redirect_to(recipient_url(outdated))
    end

    it "sends nothing for a recipient with a current key or a pending invite" do
      [ current, invited ].each do |recipient|
        expect {
          post request_key_update_recipient_path(recipient)
        }.not_to have_enqueued_mail(RecipientMailer, :key_update_request)

        expect(flash[:alert]).to eq("#{recipient.display_name} does not need to update their key.")
        expect(recipient.reload.key_update_token_digest).to be_nil
      end
    end

    it "sends nothing while the account is delivered" do
      user.update!(state: :delivered, delivered_at: Time.current)

      expect {
        post request_key_update_recipient_path(outdated)
      }.not_to have_enqueued_mail(RecipientMailer, :key_update_request)

      expect(response).to redirect_to(dashboard_path)
      expect(flash[:alert]).to eq("Your account is in delivered state and is read-only.")
      expect(outdated.reload.key_update_token_digest).to be_nil
    end

    it "cannot ask another author's recipient" do
      other = create(:recipient, :accepted, key_version: 1)

      post request_key_update_recipient_path(other)

      expect(response).to have_http_status(:not_found)
      expect(other.reload.key_update_token_digest).to be_nil
    end
  end

  describe "GET /dashboard" do
    it "counts recipients with an older key and links to the recipients page" do
      create(:recipient, :accepted, user: user, key_version: 1)
      create(:recipient, :accepted, key_version: 1) # another author's

      get dashboard_path

      notice = document.at_css("section[aria-labelledby='outdated-keys-heading']")
      expect(notice.at_css("h2").text.squish).to eq("2 recipients use an older encryption key")
      expect(notice.at_css("a[href='#{recipients_path}']").text).to eq("Review recipients")
    end

    it "uses the singular for one" do
      get dashboard_path

      expect(document.at_css("#outdated-keys-heading").text.squish).to eq("1 recipient uses an older encryption key")
    end

    it "shows nothing when every recipient has a current key" do
      outdated.recipient_key.update_columns(key_version: 2)

      get dashboard_path

      expect(document.at_css("#outdated-keys-heading")).to be_nil
    end

    it "shows nothing while the account is delivered" do
      user.update!(state: :delivered, delivered_at: Time.current)

      get dashboard_path

      expect(document.at_css("#outdated-keys-heading")).to be_nil
    end
  end

  describe "GET /recipients" do
    it "marks recipients with an older key and offers to ask them, after a warning" do
      get recipients_path

      rows = document.css("ul.divide-y > li").index_by { |li| li.at_css("p").text.strip }
      expect(rows.fetch("Olga Old").text).to include("Older key")
      expect(rows.fetch("Olga Old").text.squish).to include("tell them to expect an email from LastSignal with a link to a page that asks for their passphrase")
      expect(rows.fetch("Nina New").text).not_to include("Older key")
      expect(rows.fetch("Ivo Invited").text).not_to include("Older key")

      form = key_update_forms.sole
      expect(form["action"]).to eq(request_key_update_recipient_path(outdated))
      expect(form.at_css("button")["data-turbo-confirm"]).to eq(
        "Email Olga Old a link to update their key? The page asks for their passphrase, so make sure they expect it."
      )
    end

    it "shows when a link was sent and when it expires" do
      freeze_time do
        outdated.generate_key_update_token!

        get recipients_path

        expect(response.body).to include("Update link sent #{Time.current.strftime('%B %d, %Y')}.")
        expect(response.body).to include("It expires #{outdated.key_update_expires_at.strftime('%B %d, %Y')}")
      end
    end

    it "shows a link locked by wrong passphrases, and that asking again sends a new one" do
      outdated.generate_key_update_token!
      outdated.update_columns(key_update_failed_attempts: Recipient::KEY_UPDATE_MAX_FAILED_ATTEMPTS)

      get recipients_path
      expect(response.body).to include("It stopped working after too many wrong passphrases; asking again sends a new one.")

      travel(RecipientsController::SEND_COOLDOWN + 1.second) do
        post request_key_update_recipient_path(outdated)
        expect(outdated.reload.key_update_valid?).to be(true)
        expect(outdated.key_update_failed_attempts).to eq(0)
      end
    end

    it "disables the action while the account is delivered" do
      user.update!(state: :delivered, delivered_at: Time.current)

      get recipients_path

      expect(key_update_forms.sole.at_css("button")["disabled"]).to eq("disabled")
    end
  end

  describe "GET /recipients/:id" do
    it "marks the older key and offers to ask for an update" do
      get recipient_path(outdated)

      expect(document.at_css("#key-update")).to be_present
      expect(response.body).to include("Older key")
      expect(key_update_forms.sole["action"]).to eq(request_key_update_recipient_path(outdated))
    end

    it "shows a recipient who updated as up to date" do
      outdated.recipient_key.update_columns(key_version: 2)

      get recipient_path(outdated)

      expect(document.at_css("#key-update")).to be_nil
      expect(response.body).not_to include("Older key")
      expect(response.body).to include("v2")
    end
  end
end
