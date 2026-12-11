# frozen_string_literal: true

require "rails_helper"

# The pages a link in an email opens for a recipient or the trusted contact
# are in that person's language once the link identifies them, and in
# English when it identifies no one.
RSpec.describe "Recipient and trusted contact pages in their language", type: :request do
  let(:author) { create(:user, email: "author@example.com") }

  def document
    Nokogiri::HTML.parse(response.body)
  end

  def page_language
    document.at_css("html")["lang"]
  end

  def script_texts(id)
    JSON.parse(document.at_css("script##{id}[type='application/json']").text)
  end

  # Nothing of the person's language is left for the next request.
  after { expect(I18n.locale).to eq(:en) }

  describe "the invite page" do
    let(:recipient) { create(:recipient, user: author, locale: "it") }
    let(:raw_token) { recipient.generate_invite_token! }

    it "is in Italian for an Italian recipient, the texts of its script included" do
      get accept_invite_path(token: raw_token)

      expect(response).to have_http_status(:ok)
      expect(page_language).to eq("it")
      expect(document.title).to eq("Accetta l'invito - LastSignal")
      expect(document.at_css("h1").text).to eq("Configura la tua chiave di cifratura")
      expect(response.body).to include("<strong>author@example.com</strong> ti ha aggiunto come destinatario su LastSignal.")
      expect(response.body).to include("Questa passphrase <strong>non viene mai inviata al nostro server</strong>.")
      expect(document.at_css("#submit-btn").text.strip).to eq("Genera la chiave di cifratura")
      expect(document.at_css("footer").text).to include("LastSignal non ti chiederà mai di inviare la tua passphrase")
      expect(script_texts("invite-texts")).to include(
        "mismatch" => "Le due passphrase non coincidono.",
        "deriving" => "Calcolo della chiave di cifratura (potrebbe volerci un momento)...",
        "unsupported_key_version" => "Versione della chiave non supportata: %{version}",
        "rate_limited" => "Hai superato il limite di richieste. Riprova più tardi."
      )
    end

    it "is in English for an English recipient" do
      recipient.update!(locale: "en")

      get accept_invite_path(token: raw_token)

      expect(page_language).to eq("en")
      expect(document.title).to eq("Accept Invite - LastSignal")
      expect(document.at_css("h1").text).to eq("Set Up Your Encryption Key")
      expect(response.body).to include("<strong>author@example.com</strong> has added you as a recipient on LastSignal.")
      expect(script_texts("invite-texts")).to include("mismatch" => "Passphrases do not match.")

      # The page shows its own text for a rate limited answer, the same in English.
      throttled = JSON.parse(Rack::Attack.throttled_responder.call(nil).last.first)["error"]
      expect(script_texts("invite-texts")["rate_limited"]).to eq(throttled)
    end

    it "escapes the sender's address" do
      author.update_column(:email, "<b>x</b>@example.com")

      get accept_invite_path(token: raw_token)

      expect(response.body).to include("<strong>&lt;b&gt;x&lt;/b&gt;@example.com</strong> ti ha aggiunto")
    end

    it "tells an Italian recipient in Italian that the invite expired" do
      raw_token
      recipient.update!(invite_expires_at: 1.day.ago)

      get accept_invite_path(token: raw_token)

      expect(response).to redirect_to(login_path)
      expect(flash[:alert]).to eq("Questo invito è scaduto. Chiedi al mittente di inviartelo di nuovo.")
    end

    it "answers a link that identifies no one in English" do
      get accept_invite_path(token: "unknown")

      expect(response).to redirect_to(login_path)
      expect(flash[:alert]).to eq("Invalid invite link.")

      post accept_invite_path(token: "unknown"), params: {}, as: :json
      expect(JSON.parse(response.body)["error"]).to eq("Invalid invite link.")
    end

    it "answers the page's requests in Italian" do
      post accept_invite_path(token: raw_token), params: {}, as: :json

      expect(response).to have_http_status(:unprocessable_content)
      expect(JSON.parse(response.body)["error"]).to eq("Mancano dei parametri obbligatori.")
    end
  end

  describe "the key update page" do
    let(:recipient) { create(:recipient, :accepted, user: author, key_version: 1, locale: "it") }
    let!(:raw_token) { recipient.generate_key_update_token! }

    it "is in Italian for an Italian recipient, the texts of its script included" do
      get key_update_path(token: raw_token)

      expect(response).to have_http_status(:ok)
      expect(page_language).to eq("it")
      expect(document.at_css("h1").text).to eq("Aggiorna la tua chiave di cifratura")
      expect(document.at_css("#update-btn").text.strip).to eq("Aggiorna la mia chiave")
      address_item = document.at_css("li:contains('Controlla che')")
      expect(address_item.inner_html).to match(%r{\AControlla che l'indirizzo di questa pagina inizi con <strong>https?://[^<]+</strong>\.\z})
      expect(response.body).to include("Dopo 5 passphrase sbagliate questo link smette di funzionare")
      expect(script_texts("key-update-texts")).to include(
        "enter_passphrase" => "Inserisci la tua passphrase.",
        "rewrap_failed" => "Non è stato possibile spostare uno dei tuoi messaggi sulla nuova chiave, " \
                           "quindi non è stato cambiato nulla. Avvisa %{sender}."
      )
    end

    it "is in English for an English recipient" do
      recipient.update!(locale: "en")

      get key_update_path(token: raw_token)

      expect(page_language).to eq("en")
      expect(document.at_css("h1").text).to eq("Update Your Encryption Key")
      expect(script_texts("key-update-texts")).to include("enter_passphrase" => "Please enter your passphrase.")
    end

    it "answers a wrong passphrase in Italian" do
      post unlock_key_update_path(token: raw_token), params: { proof_b64u: "AAAA" }, as: :json

      expect(response).to have_http_status(:unprocessable_content)
      expect(JSON.parse(response.body)["error"]).to eq(
        "Questa passphrase non corrisponde alla tua chiave. Controllala e riprova: questo link consente ancora 4 tentativi."
      )
    end

    it "refuses in Italian once the sender's messages are delivered" do
      author.update_columns(state: "delivered", delivered_at: Time.current)

      get key_update_path(token: raw_token)

      expect(response).to redirect_to(login_path)
      expect(flash[:alert]).to start_with("L'account del mittente ora è in sola lettura")
    end

    it "answers a link that identifies no one in English" do
      get key_update_path(token: "unknown")

      expect(flash[:alert]).to eq(KeyUpdatesController::INVALID_LINK)
    end
  end

  describe "the delivery page" do
    let(:author) { create(:user, :delivered, email: "author@example.com", delivered_at: Time.utc(2026, 12, 11, 9, 30)) }
    let(:recipient) { create(:recipient, :accepted, user: author, locale: "it") }
    let(:raw_token) { SecureRandom.urlsafe_base64(32) }

    before do
      create(:message_recipient, message: create(:message, user: author), recipient: recipient)
      create(:message_recipient, message: create(:message, user: author), recipient: recipient, delivery_delay_hours: 24 * 30)
      create(:delivery_token, recipient: recipient, raw_token: raw_token)
    end

    it "is in Italian for an Italian recipient, with Italian dates and the texts of its script" do
      travel_to Time.utc(2026, 12, 11, 10) do
        get delivery_path(token: raw_token)
      end

      expect(response).to have_http_status(:ok)
      expect(page_language).to eq("it")
      expect(document.at_css("h1").text).to eq("Hai dei messaggi")
      expect(response.body).to include("Da: <strong>author@example.com</strong>")
      expect(response.body).to include("Messaggio disponibile dal giorno 10 gennaio 2027 alle 09:30 UTC")
      expect(document.at_css("#decrypt-btn-text").text).to eq("Decifra i messaggi")
      expect(document.text).to include("La tua passphrase non viene mai inviata al nostro server")
      expect(script_texts("delivery-texts")).to include(
        "none_decrypted" => "Non è stato possibile decifrare nessun messaggio. Controlla la tua passphrase.",
        "decrypting_message" => "Decifratura del messaggio %{number}...",
        "untitled" => "Messaggio senza titolo"
      )
    end

    it "is in English for an English recipient" do
      recipient.update!(locale: "en")

      travel_to Time.utc(2026, 12, 11, 10) do
        get delivery_path(token: raw_token)
      end

      expect(page_language).to eq("en")
      expect(document.at_css("h1").text).to eq("You Have Messages")
      expect(response.body).to include("Message available on January 10, 2027 at 09:30 UTC")
      expect(script_texts("delivery-texts")).to include("untitled" => "Untitled Message")
    end

    it "answers a link that identifies no one in English" do
      get delivery_path(token: "unknown")

      expect(flash[:alert]).to eq("Invalid or revoked delivery link.")
    end
  end

  describe "the trusted contact page" do
    let(:author) { create(:user, :in_cooldown, email: "author@example.com") }
    let(:contact) { create(:trusted_contact, user: author, locale: "it", pause_duration_hours: 24) }
    let!(:raw_token) { contact.generate_token! }

    it "is in Italian for an Italian contact" do
      get trusted_contact_path(token: raw_token)

      expect(response).to have_http_status(:ok)
      expect(page_language).to eq("it")
      expect(document.title).to eq("Conferma della persona di fiducia - LastSignal")
      expect(response.body).to include("<strong>author@example.com</strong> ti ha indicato come persona di fiducia.")
      expect(response.body).to include("la consegna verrà rimandata di <strong>1 giorno</strong>.")
      expect(document.at_css("button[type='submit']").text.strip).to eq("Confermo che sta bene")
    end

    it "is in English for an English contact, as it has always been" do
      contact.update!(locale: "en")

      get trusted_contact_path(token: raw_token)

      expect(page_language).to eq("en")
      expect(response.body).to include("Confirm status")
      expect(response.body).to include("Confirming will extend delivery by <strong>1 days</strong>.")
    end

    it "confirms in Italian, with the end of the pause as an Italian date" do
      travel_to Time.utc(2026, 12, 11, 10, 15) do
        post trusted_contact_confirm_path(token: raw_token)
      end

      expect(response).to have_http_status(:ok)
      expect(page_language).to eq("it")
      expect(document.at_css("h1").text).to eq("Conferma ricevuta")
      expect(response.body).to include("La consegna è sospesa fino al giorno <strong>12 dicembre 2026 alle 10:15 UTC</strong>.")
    end

    it "confirms in English for an English contact" do
      contact.update!(locale: "en")

      travel_to Time.utc(2026, 12, 11, 10, 15) do
        post trusted_contact_confirm_path(token: raw_token)
      end

      expect(response.body).to include("Delivery is paused until <strong>December 12, 2026 at 10:15 UTC</strong>.")
    end

    it "refuses in Italian a link that is no longer of use" do
      author.update_columns(state: "active")

      get trusted_contact_path(token: raw_token)

      expect(response).to redirect_to(login_path)
      expect(flash[:alert]).to eq("Link per la persona di fiducia non valido o scaduto.")
    end

    it "answers a link that identifies no one in English" do
      get trusted_contact_path(token: "unknown")

      expect(flash[:alert]).to eq("Invalid or expired trusted contact link.")
    end
  end
end
