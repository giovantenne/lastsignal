# frozen_string_literal: true

require "rails_helper"

# The recipient's pages in Italian, through the real cryptography, under the
# production content security policy: the texts the scripts show come from
# a JSON block of the page.
RSpec.describe "Recipient pages in Italian", type: :system do
  let(:author) { create(:user) }
  let(:passphrase) { "la passphrase di Anna, lunga abbastanza" }
  let(:plaintext) { "Ciao Anna.\nCon affetto." }

  it "takes an Italian recipient from the invite to reading the message" do
    anna, invite_token = invite_recipient(author, email: "anna@example.com")
    anna.update!(locale: "it")

    visit accept_invite_path(token: invite_token)
    expect(page).to have_css("html[lang='it']", visible: :all)
    expect(page).to have_css("h1", text: "Configura la tua chiave di cifratura")

    fill_in "passphrase", with: "corta"
    click_on "Genera la chiave di cifratura"
    expect(page).to have_css("#error-message", text: "La passphrase deve avere almeno 12 caratteri.")

    fill_in "passphrase", with: passphrase
    fill_in "passphrase-confirm", with: "#{passphrase}, ma diversa"
    click_on "Genera la chiave di cifratura"
    expect(page).to have_css("#error-message", text: "Le due passphrase non coincidono.")

    fill_in "passphrase-confirm", with: passphrase
    fill_in "passphrase-hint", with: "Il nostro primo viaggio"
    click_on "Genera la chiave di cifratura"
    expect(page).to have_text("È tutto pronto!")
    expect_passphrase_fields_cleared("passphrase", "passphrase-confirm")
    expect_no_csp_violations
    expect(anna.reload.recipient_key.key_version).to eq(RecipientKey::CURRENT_KEY_VERSION)

    sign_in_through_browser(author)
    write_message(plaintext: plaintext, recipients: [ anna ], label: "Per Anna")
    delivery_token = deliver_messages(author).fetch("anna@example.com")
    delivery_email = ActionMailer::Base.deliveries.find { |mail| mail.to == [ "anna@example.com" ] }
    expect(delivery_email.subject).to eq("Hai 1 messaggio in attesa su #{AppConfig.smtp_from_name}")

    visit delivery_path(token: delivery_token)
    expect(page).to have_css("html[lang='it']", visible: :all)
    expect(page).to have_button("Decifra i messaggi")

    click_on "Mostra il suggerimento"
    expect(page).to have_text("Il nostro primo viaggio")
    expect(page).to have_button("Nascondi il suggerimento")

    click_on "Decifra i messaggi"
    expect(page).to have_css("#error-message", text: "Inserisci la tua passphrase.")

    fill_in "passphrase", with: "una passphrase sbagliata ma lunga"
    click_on "Decifra i messaggi"
    expect(page).to have_css("#error-message",
                             text: "Non è stato possibile decifrare nessun messaggio. Controlla la tua passphrase.")
    expect(page).to have_button("Decifra i messaggi", disabled: false)

    fill_in "passphrase", with: passphrase
    click_on "Decifra i messaggi"
    expect(page).to have_text("Messaggi decifrati correttamente")
    within("#messages-list") do
      expect(page).to have_css("h3", text: "Per Anna")
      expect(find("pre").evaluate_script("this.textContent")).to eq(plaintext)
    end
    expect_passphrase_fields_cleared("passphrase")
    expect_no_csp_violations
  end
end
