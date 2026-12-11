# frozen_string_literal: true

require "rails_helper"

# The owner chooses the language of each recipient's and of the trusted
# contact's emails and pages. The owner's own pages stay in English.
RSpec.describe "Choosing the language of recipients and the trusted contact", type: :request do
  # Each language, named in itself, in the order of available_locales.
  let(:language_choices) do
    I18n.available_locales.map { |locale| [ I18n.t(:language_name, locale: locale), locale.to_s ] }
  end

  it "offers English and Italian" do
    expect(language_choices).to include([ "English", "en" ], [ "Italiano", "it" ])
  end

  let(:user) { create(:user) }

  before { sign_in_as(user) }

  def language_select(name)
    Nokogiri::HTML.parse(response.body).at_css("select[name='#{name}']")
  end

  def options(select)
    select.css("option").map { |option| [ option.text, option["value"] ] }
  end

  describe "recipients" do
    it "offers each language named in itself, English first, on the new recipient form" do
      get new_recipient_path

      expect(response.body).to include("Language of emails and pages")
      select = language_select("recipient[locale]")
      expect(options(select)).to eq(language_choices)
      expect(select.at_css("option[selected]")["value"]).to eq("en")
    end

    it "saves the language of a new recipient, whose invite is in that language" do
      expect {
        post recipients_path, params: { recipient: { email: "anna@example.com", name: "Anna", locale: "it" } }
      }.to have_enqueued_mail(RecipientMailer, :invite)

      recipient = user.recipients.find_by!(email: "anna@example.com")
      expect(recipient.locale).to eq("it")

      perform_enqueued_jobs
      expect(ActionMailer::Base.deliveries.last.subject).to eq(
        "#{user.email} ti ha aggiunto come destinatario su #{AppConfig.smtp_from_name}"
      )
    end

    it "keeps English for a new recipient when no language is sent" do
      post recipients_path, params: { recipient: { email: "bruno@example.com" } }

      expect(user.recipients.find_by!(email: "bruno@example.com").locale).to eq("en")
    end

    it "refuses a language that is not available" do
      expect {
        post recipients_path, params: { recipient: { email: "carla@example.com", locale: "xx" } }
      }.not_to change(Recipient, :count)

      expect(response).to have_http_status(:unprocessable_content)
    end

    it "shows the recipient's language on the edit form" do
      recipient = create(:recipient, user: user, locale: "it")

      get edit_recipient_path(recipient)

      select = language_select("recipient[locale]")
      expect(options(select)).to eq(language_choices)
      expect(select.at_css("option[selected]")["value"]).to eq("it")
    end

    it "changes the language without sending anything or touching the links" do
      recipient = create(:recipient, user: user)
      before = recipient.attributes.except("locale", "updated_at")

      expect {
        patch recipient_path(recipient), params: { recipient: { email: recipient.email, name: recipient.name, locale: "it" } }
      }.not_to have_enqueued_mail

      expect(response).to redirect_to(recipients_path)
      expect(flash[:notice]).to eq("Recipient updated.")
      expect(recipient.reload.locale).to eq("it")
      expect(recipient.attributes.except("locale", "updated_at")).to eq(before)
    end

    it "changes the language of an accepted recipient without touching their key" do
      recipient = create(:recipient, :accepted, user: user)
      key_before = recipient.recipient_key.attributes

      patch recipient_path(recipient), params: { recipient: { email: recipient.email, locale: "it" } }

      expect(recipient.reload.locale).to eq("it")
      expect(recipient.recipient_key.reload.attributes).to eq(key_before)
      expect(recipient).to be_accepted
    end
  end

  describe "the trusted contact" do
    def account_params(contact)
      {
        user: {
          checkin_interval_days: "",
          checkin_attempts: "",
          checkin_attempt_interval_days: "",
          trusted_contact_attributes: { name: "", email: "", pause_duration_days: "", locale: "en" }.merge(contact)
        }
      }
    end

    it "offers each language named in itself on the account settings form" do
      get edit_account_path

      select = language_select("user[trusted_contact_attributes][locale]")
      expect(options(select)).to eq(language_choices)
      expect(select.at_css("option[selected]")["value"]).to eq("en")
    end

    it "saves the language of a new trusted contact" do
      patch account_path, params: account_params(email: "jordan@example.com", locale: "it")

      expect(response).to redirect_to(account_path)
      expect(user.reload.trusted_contact).to have_attributes(email: "jordan@example.com", locale: "it")
    end

    it "adds no trusted contact when only the language is sent" do
      patch account_path, params: account_params(locale: "it")

      expect(response).to redirect_to(account_path)
      expect(user.reload.trusted_contact).to be_nil
    end

    it "changes the language of the trusted contact without withdrawing their link" do
      contact = create(:trusted_contact, user: user, email: "jordan@example.com")
      raw_token = contact.generate_token!
      before = contact.reload.attributes.except("locale", "updated_at")

      expect {
        patch account_path, params: account_params(id: contact.id, name: contact.name, email: contact.email,
                                                   pause_duration_days: contact.pause_duration_hours / 24, locale: "it")
      }.not_to have_enqueued_mail

      expect(response).to redirect_to(account_path)
      expect(contact.reload.locale).to eq("it")
      expect(contact.attributes.except("locale", "updated_at")).to eq(before)
      expect(TrustedContact.find_by_token(raw_token)).to eq(contact)
    end

    it "shows the trusted contact's language on the form" do
      create(:trusted_contact, user: user, locale: "it")

      get edit_account_path

      expect(language_select("user[trusted_contact_attributes][locale]").at_css("option[selected]")["value"]).to eq("it")
    end
  end
end
