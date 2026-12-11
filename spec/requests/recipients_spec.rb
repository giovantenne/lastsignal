# frozen_string_literal: true

require "rails_helper"

RSpec::Matchers.define_negated_matcher :not_change, :change
RSpec::Matchers.define_negated_matcher :not_have_enqueued_mail, :have_enqueued_mail

RSpec.describe "Recipients", type: :request do
  let(:user) { create(:user) }

  before { sign_in_as(user) }

  describe "GET /recipients" do
    it "lists user's recipients" do
      recipient = create(:recipient, user: user)
      other_recipient = create(:recipient) # belongs to another user

      get recipients_path

      expect(response).to have_http_status(:ok)
      expect(response.body).to include(recipient.email)
      expect(response.body).not_to include(other_recipient.email)
    end

    context "when not authenticated" do
      it "redirects to login" do
        delete logout_path
        get recipients_path
        expect(response).to redirect_to(login_path)
      end
    end
  end

  describe "GET /recipients/new" do
    it "renders new recipient form" do
      get new_recipient_path
      expect(response).to have_http_status(:ok)
    end
  end

  describe "POST /recipients when the account has as many recipients as it may" do
    before do
      stub_const("AppConfig::RECIPIENTS_PER_USER_MAX", 2)
      create_list(:recipient, 2, user: user)
    end

    it "adds none, sends no invite and says why" do
      expect {
        post recipients_path, params: { recipient: { email: "one-more@example.com", name: "One more" } }
      }.to not_change(Recipient, :count).and(not_have_enqueued_mail(RecipientMailer, :invite))

      expect(response).to have_http_status(:unprocessable_content)
      expect(response.body).to include("An account can have at most 2 recipients.")
    end
  end

  describe "emails to recipients in a day" do
    before do
      stub_const("AppConfig::RECIPIENT_EMAILS_PER_USER_PER_DAY", 2)
      2.times { |n| post recipients_path, params: { recipient: { email: "first#{n}@example.com" } } }
    end

    it "adds no recipient once the account has sent as many as it may, and says why" do
      expect {
        post recipients_path, params: { recipient: { email: "third@example.com" } }
      }.to not_change(Recipient, :count).and(not_have_enqueued_mail(RecipientMailer, :invite))

      expect(response).to have_http_status(:unprocessable_content)
      expect(response.body).to include("This account has emailed recipients 2 times in the last 24 hours")
    end

    it "counts the invites that deleted recipients were sent" do
      user.recipients.destroy_all

      post recipients_path, params: { recipient: { email: "again@example.com" } }

      expect(response).to have_http_status(:unprocessable_content)
    end

    it "does not change the address of an invited recipient, which would send another" do
      recipient = user.recipients.first

      expect {
        patch recipient_path(recipient), params: { recipient: { email: "elsewhere@example.com" } }
      }.not_to have_enqueued_mail(RecipientMailer, :invite)

      expect(response).to have_http_status(:unprocessable_content)
      expect(recipient.reload.email).to eq("first0@example.com")
    end

    it "still lets other changes through" do
      recipient = user.recipients.first

      patch recipient_path(recipient), params: { recipient: { name: "A name" } }

      expect(recipient.reload.name).to eq("A name")
    end

    it "takes an address that differs only in case or spaces as the same one" do
      recipient = user.recipients.first

      patch recipient_path(recipient), params: { recipient: { email: " FIRST0@Example.com ", name: "Renamed" } }

      expect(recipient.reload.name).to eq("Renamed")
    end

    it "lets an accepted recipient's address change, which sends no invite" do
      recipient = user.recipients.first
      recipient.update_columns(state: "accepted")

      patch recipient_path(recipient), params: { recipient: { email: "moved@example.com" } }

      expect(recipient.reload.email).to eq("moved@example.com")
    end

    it "does not send an invite again" do
      recipient = user.recipients.first
      recipient.update_columns(invite_sent_at: 1.hour.ago)

      expect {
        post resend_invite_recipient_path(recipient)
      }.not_to have_enqueued_mail(RecipientMailer, :invite)
      expect(flash[:alert]).to include("emailed recipients 2 times")
    end

    it "counts invites sent again, and key update requests" do
      user.recipients.destroy_all
      AuditLog.where(user: user, action: "recipient_invite_sent").delete_all
      AuditLog.create!(user: user, action: "recipient_invite_sent", actor_type: "system")
      AuditLog.create!(user: user, action: "recipient_key_update_requested", actor_type: "user")

      post recipients_path, params: { recipient: { email: "third@example.com" } }

      expect(response).to have_http_status(:unprocessable_content)
    end

    it "does not send a key update request" do
      recipient = create(:recipient, :accepted, user: user, key_version: 1)

      expect {
        post request_key_update_recipient_path(recipient)
      }.not_to have_enqueued_mail(RecipientMailer, :key_update_request)
      expect(flash[:alert]).to include("emailed recipients 2 times")
    end

    it "shows what is wrong with the form before the limit" do
      post recipients_path, params: { recipient: { email: "not an address" } }

      expect(response.body).to include("Email is invalid")
      expect(response.body).not_to include("emailed recipients 2 times")
    end

    it "says so, rather than asking to wait a few minutes, when an invite was also sent recently" do
      recipient = user.recipients.first

      post resend_invite_recipient_path(recipient)

      expect(flash[:alert]).to include("emailed recipients 2 times")
    end

    it "shows what is wrong with a new address before the limit" do
      recipient = user.recipients.first

      patch recipient_path(recipient), params: { recipient: { email: "not an address" } }

      expect(response.body).to include("Email is invalid")
      expect(response.body).not_to include("emailed recipients 2 times")
    end

    it "says so, rather than asking to wait a few minutes, when a key update link was also sent recently" do
      recipient = create(:recipient, :accepted, user: user, key_version: 1)
      recipient.update_columns(key_update_sent_at: 1.minute.ago)

      post request_key_update_recipient_path(recipient)

      expect(flash[:alert]).to include("emailed recipients 2 times")
    end

    it "lets the account invite again a day later" do
      travel 24.hours + 1.minute

      expect {
        post recipients_path, params: { recipient: { email: "tomorrow@example.com" } }
      }.to have_enqueued_mail(RecipientMailer, :invite)
    end
  end

  describe "POST /recipients" do
    context "with valid params" do
      let(:valid_params) { { recipient: { email: "newrecipient@example.com", name: "John Doe" } } }

      it "creates a recipient" do
        expect {
          post recipients_path, params: valid_params
        }.to change(Recipient, :count).by(1)
      end

      it "sends invite email" do
        expect {
          post recipients_path, params: valid_params
        }.to have_enqueued_mail(RecipientMailer, :invite)
      end

      it "creates audit log" do
        expect {
          post recipients_path, params: valid_params
        }.to change(AuditLog, :count).by(2)
      end

      it "redirects to recipients list" do
        post recipients_path, params: valid_params
        expect(response).to redirect_to(recipients_path)
      end
    end

    context "with invalid params" do
      it "does not create recipient with invalid email" do
        expect {
          post recipients_path, params: { recipient: { email: "invalid", name: "Test" } }
        }.not_to change(Recipient, :count)
      end

      it "renders form with errors" do
        post recipients_path, params: { recipient: { email: "invalid" } }
        expect(response).to have_http_status(:unprocessable_content)
      end
    end

    context "with duplicate email for same user" do
      before { create(:recipient, user: user, email: "existing@example.com") }

      it "does not create duplicate" do
        expect {
          post recipients_path, params: { recipient: { email: "existing@example.com" } }
        }.not_to change(Recipient, :count)
      end
    end
  end

  describe "DELETE /recipients/:id" do
    let!(:recipient) { create(:recipient, user: user) }

    it "deletes the recipient" do
      expect {
        delete recipient_path(recipient)
      }.to change(Recipient, :count).by(-1)
    end

    it "redirects to recipients list" do
      delete recipient_path(recipient)
      expect(response).to redirect_to(recipients_path)
    end

    it "cannot delete other user's recipient" do
      other_recipient = create(:recipient)
      delete recipient_path(other_recipient)
      expect(response).to have_http_status(:not_found)
    end
  end

  # A link already sent went to the old address. After the author corrects
  # the address, whoever reads the old mailbox must not be able to use it.
  describe "PATCH /recipients/:id" do
    def invite_tokens_sent
      tokens = []
      allow(RecipientMailer).to receive(:invite).and_wrap_original do |original, recipient, raw_token|
        tokens << [ recipient.email, raw_token ]
        original.call(recipient, raw_token)
      end
      tokens
    end

    def accept_with(raw_token)
      post accept_invite_path(token: raw_token), params: {
        public_key_b64u: Base64.urlsafe_encode64(SecureRandom.random_bytes(1216), padding: false),
        kdf_salt_b64u: Base64.urlsafe_encode64(SecureRandom.random_bytes(16), padding: false),
        kdf_params: AppConfig.kdf_params,
        key_version: RecipientKey::CURRENT_KEY_VERSION
      }, as: :json
    end

    context "when the recipient has not accepted yet" do
      let(:recipient) { create(:recipient, user: user, email: "wrong@example.com") }
      let!(:old_token) { recipient.generate_invite_token! }

      it "stops the invite link sent to the old address from working" do
        patch recipient_path(recipient), params: { recipient: { email: "right@example.com" } }

        get accept_invite_path(token: old_token)
        expect(response).to redirect_to(login_path)
        expect(flash[:alert]).to eq("Invalid invite link.")

        accept_with(old_token)
        expect(response).to have_http_status(:not_found)
        expect(recipient.reload).to be_invited
        expect(recipient.recipient_key).to be_nil
      end

      it "sends a new invite to the new address and says so" do
        sent = invite_tokens_sent

        expect {
          patch recipient_path(recipient), params: { recipient: { email: "Right@Example.com" } }
        }.to have_enqueued_mail(RecipientMailer, :invite).once

        expect(response).to redirect_to(recipients_path)
        expect(flash[:notice]).to eq(
          "Recipient updated. A new invite was sent to right@example.com; the link sent to the previous address no longer works."
        )
        email, new_token = sent.sole
        expect(email).to eq("right@example.com")
        expect(new_token).not_to eq(old_token)

        get accept_invite_path(token: new_token)
        expect(response).to have_http_status(:ok)
        accept_with(new_token)
        expect(response).to have_http_status(:ok)
        expect(recipient.reload).to be_accepted
      end

      it "records the change and the new invite in the audit log, without tokens" do
        patch recipient_path(recipient), params: { recipient: { email: "right@example.com" } }

        expect(AuditLog.for_action("recipient_email_changed").sole)
          .to have_attributes(user_id: user.id, actor_type: "user", metadata: { "recipient_id" => recipient.id })
        expect(AuditLog.for_action("recipient_invite_sent").sole)
          .to have_attributes(user_id: user.id, actor_type: "system", metadata: { "recipient_id" => recipient.id })
      end
    end

    context "when the recipient was asked to update their key" do
      let(:recipient) { create(:recipient, :accepted, user: user, key_version: 1, email: "wrong@example.com") }
      let!(:old_token) { recipient.generate_key_update_token! }

      it "stops the key update link sent to the old address from working" do
        get key_update_path(token: old_token)
        expect(response).to have_http_status(:ok)

        # Nothing to the recipient; the author is told of the change.
        expect {
          patch recipient_path(recipient), params: { recipient: { email: "right@example.com" } }
        }.not_to have_enqueued_mail(RecipientMailer)

        expect(response).to redirect_to(recipients_path)
        expect(flash[:notice]).to eq("Recipient updated. The key update link sent to the previous address no longer works.")
        expect(recipient.reload).to have_attributes(
          email: "right@example.com", key_update_token_digest: nil, key_update_sent_at: nil, key_update_expires_at: nil
        )

        get key_update_path(token: old_token)
        expect(response).to redirect_to(login_path)
        expect(flash[:alert]).to eq(KeyUpdatesController::INVALID_LINK)

        post key_update_path(token: old_token), params: {}, as: :json
        expect(response).to have_http_status(:not_found)
        expect(recipient.recipient_key.reload.key_version).to eq(1)
      end

      it "records the change in the audit log, without tokens" do
        patch recipient_path(recipient), params: { recipient: { email: "right@example.com" } }

        expect(AuditLog.for_action("recipient_email_changed").sole)
          .to have_attributes(user_id: user.id, actor_type: "user", metadata: { "recipient_id" => recipient.id })
        expect(AuditLog.for_action("recipient_invite_sent")).to be_empty
      end

      it "lets the author ask again right away, for the new address" do
        patch recipient_path(recipient), params: { recipient: { email: "right@example.com" } }

        expect {
          post request_key_update_recipient_path(recipient)
        }.to have_enqueued_mail(RecipientMailer, :key_update_request).with(recipient.reload, String)
      end
    end

    it "keeps the links when the address stays the same" do
      invited = create(:recipient, user: user, email: "invited@example.com")
      invite_token = invited.generate_invite_token!
      outdated = create(:recipient, :accepted, user: user, key_version: 1, email: "outdated@example.com")
      key_update_token = outdated.generate_key_update_token!

      expect {
        patch recipient_path(invited), params: { recipient: { email: " Invited@example.com", name: "New Name" } }
        patch recipient_path(outdated), params: { recipient: { email: "outdated@example.com", name: "Other Name" } }
      }.not_to have_enqueued_mail

      expect(flash[:notice]).to eq("Recipient updated.")
      expect(invited.reload.name).to eq("New Name")
      expect(Recipient.find_by_invite_token(invite_token)).to eq(invited)
      expect(invited.invite_valid?).to be(true)
      expect(Recipient.find_by_key_update_token(key_update_token)).to eq(outdated)
      expect(outdated.reload.key_update_valid?).to be(true)
      expect(AuditLog.for_action("recipient_email_changed")).to be_empty
    end

    it "keeps the links when the new address is refused" do
      invited = create(:recipient, user: user)
      invite_token = invited.generate_invite_token!

      expect {
        patch recipient_path(invited), params: { recipient: { email: "not an address" } }
      }.not_to have_enqueued_mail

      expect(response).to have_http_status(:unprocessable_content)
      expect(Recipient.find_by_invite_token(invite_token)).to eq(invited)
      expect(AuditLog.for_action("recipient_email_changed")).to be_empty
    end

    it "cannot change another author's recipient" do
      other = create(:recipient)

      patch recipient_path(other), params: { recipient: { email: "right@example.com" } }

      expect(response).to have_http_status(:not_found)
      expect(other.reload.email).not_to eq("right@example.com")
    end
  end

  describe "POST /recipients/:id/resend_invite" do
    context "when recipient is invited" do
      let(:recipient) { create(:recipient, user: user, state: "invited", invite_sent_at: 1.hour.ago) }

      it "resends invite email" do
        expect {
          post resend_invite_recipient_path(recipient)
        }.to have_enqueued_mail(RecipientMailer, :invite)
      end

      it "redirects to recipients list" do
        post resend_invite_recipient_path(recipient)
        expect(response).to redirect_to(recipients_path)
      end

      it "resends the invite of a recipient whose stored row today's validations would refuse" do
        create(:recipient, user: user, email: "stored@example.com")
        recipient.update_columns(email: "Stored@Example.com")

        expect {
          post resend_invite_recipient_path(recipient)
        }.to have_enqueued_mail(RecipientMailer, :invite)

        expect(response).to redirect_to(recipients_path)
      end

      # Each new link replaces the one the recipient may be about to use.
      it "does not send another invite while the previous one is less than 10 minutes old" do
        post resend_invite_recipient_path(recipient)
        invite = recipient.reload.slice(:invite_token_digest, :invite_sent_at, :invite_expires_at)

        travel 9.minutes do
          expect {
            25.times { post resend_invite_recipient_path(recipient) }
          }.not_to have_enqueued_mail
        end

        expect(response).to redirect_to(recipients_path)
        expect(flash[:alert]).to eq(
          "An invite was sent to #{recipient.email} 9 minutes ago. You can send another in a few minutes."
        )
        expect(flash[:notice]).to be_nil
        expect(recipient.reload.slice(:invite_token_digest, :invite_sent_at, :invite_expires_at)).to eq(invite)
        expect(AuditLog.for_action("recipient_invite_sent").count).to eq(1)
      end

      it "sends another invite once 10 minutes have passed" do
        post resend_invite_recipient_path(recipient)

        travel 10.minutes + 1.second do
          expect {
            post resend_invite_recipient_path(recipient)
          }.to have_enqueued_mail(RecipientMailer, :invite).once
        end
        expect(flash[:notice]).to eq("Invite resent to #{recipient.email}.")
      end

      it "does not resend the invite of a recipient who was just added" do
        post recipients_path, params: { recipient: { email: "new@example.com" } }
        added = user.recipients.find_by!(email: "new@example.com")

        expect {
          post resend_invite_recipient_path(added)
        }.not_to have_enqueued_mail

        expect(flash[:alert]).to eq(
          "An invite was sent to new@example.com less than a minute ago. You can send another in a few minutes."
        )
      end
    end

    context "when recipient has accepted" do
      let(:recipient) { create(:recipient, :accepted, user: user) }

      it "does not resend invite" do
        expect {
          post resend_invite_recipient_path(recipient)
        }.not_to have_enqueued_mail(RecipientMailer, :invite)
      end

      it "shows alert message" do
        post resend_invite_recipient_path(recipient)
        expect(flash[:alert]).to include("already accepted")
      end
    end
  end
end
