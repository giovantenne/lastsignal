# frozen_string_literal: true

require "rails_helper"

# Emails to a recipient or the trusted contact are in that person's
# language, subject included, whatever the locale of the code that sends
# them. Emails to the owner are in English.
RSpec.describe "Email language", type: :mailer do
  let(:app_name) { AppConfig.smtp_from_name }
  let(:author) { create(:user, email: "author@example.com") }
  let(:raw_token) { SecureRandom.urlsafe_base64(32) }

  def parts(mail)
    { html: mail.html_part.decoded, text: mail.text_part.decoded }
  end

  def html_language(mail)
    Nokogiri::HTML.parse(mail.html_part.decoded).at_css("html")["lang"]
  end

  describe "RecipientMailer#invite" do
    let(:recipient) { create(:recipient, user: author, locale: "it") }
    let(:mail) { RecipientMailer.invite(recipient, raw_token) }

    it "is in Italian for an Italian recipient, subject and both parts" do
      expect(mail.subject).to eq("author@example.com ti ha aggiunto come destinatario su #{app_name}")
      expect(html_language(mail)).to eq("it")

      html, text = parts(mail).values_at(:html, :text)
      expect(html).to include("<h1>Hai ricevuto un invito come destinatario</h1>")
      expect(html).to include("<strong>author@example.com</strong> ti ha aggiunto come destinatario su #{app_name}.")
      expect(html).to include(">Configura la tua chiave di cifratura</a>")
      expect(html.squish).to include("non ti chiederà mai di inviare la tua passphrase a nessuno")

      expect(text).to start_with("Hai ricevuto un invito come destinatario su #{app_name}\n")
      expect(text).to include("CHE COS'È #{app_name.upcase}?")
      expect(text).to include("COSA DEVI FARE\n")
      expect(text).to include("Configura qui la tua chiave di cifratura:\n#{accept_invite_url(token: raw_token)}")
      expect(text).to include("Questo link di invito scade tra #{AppConfig.invite_token_ttl_days} giorni.")
      expect(text).to include("AVVISO DI SICUREZZA\n")
      expect(text).to include("Questo è un messaggio automatico di #{app_name}. Non rispondere a questa email.")

      [ html, text ].each { |part| expect(part).not_to include("passphrase that only you will know") }
    end

    it "stays in English for an English recipient, whatever the current locale" do
      recipient.update!(locale: "en")

      mail = I18n.with_locale(:it) { RecipientMailer.invite(recipient, raw_token) }

      expect(mail.subject).to eq("author@example.com has added you as a recipient on #{app_name}")
      expect(html_language(mail)).to eq("en")
      expect(mail.text_part.decoded).to include("WHAT IS #{app_name.upcase}?")
      expect(mail.text_part.decoded).to include("This invite link expires in #{AppConfig.invite_token_ttl_days} days.")
    end

    it "is in Italian when sent from an English request, by a job" do
      ActionMailer::Base.deliveries.clear
      perform_enqueued_jobs { RecipientMailer.invite(recipient, raw_token).deliver_later }

      expect(ActionMailer::Base.deliveries.sole.subject).to start_with("author@example.com ti ha aggiunto")
    end
  end

  describe "RecipientMailer#key_update_request" do
    let(:recipient) { create(:recipient, :accepted, user: author, key_version: 1, locale: "it") }
    let(:mail) { RecipientMailer.key_update_request(recipient, raw_token) }

    it "is in Italian for an Italian recipient, subject and both parts" do
      expect(mail.subject).to eq("author@example.com ti chiede di aggiornare la tua chiave di cifratura su #{app_name}")
      expect(html_language(mail)).to eq("it")

      html, text = parts(mail).values_at(:html, :text)
      expect(html).to include("<h1>Aggiorna la tua chiave di cifratura</h1>")
      expect(html).to match(%r{il cui indirizzo inizia con <strong>https?://[^<]+</strong>\.})
      expect(html).to include("<code>#{key_update_url(token: raw_token)}</code>")

      expect(text).to start_with("Aggiorna la tua chiave di cifratura su #{app_name}\n")
      expect(text).to include("PERCHÉ?\n")
      expect(text).to include("Questo link scade tra #{AppConfig.key_update_token_ttl_days} giorni e funziona una sola volta.")
      expect(text).to include("ignorare questa email non cambia nulla, ma avvisa author@example.com")
    end
  end

  describe "RecipientMailer#delivery" do
    let(:author) do
      create(:user, :delivered, email: "author@example.com", delivered_at: Time.utc(2026, 12, 11, 9, 30))
    end
    let(:recipient) { create(:recipient, :accepted, user: author, locale: "it") }
    let(:delayed) do
      create(:message_recipient, message: create(:message, user: author, label: "Per dopo"), recipient: recipient,
                                 delivery_delay_hours: 24 * 30)
    end

    it "is in Italian for an Italian recipient, subject, both parts and dates" do
      mail = RecipientMailer.delivery(recipient, raw_token, 1, [ delayed ])

      expect(mail.subject).to eq("Hai 2 messaggi in attesa su #{app_name}")
      expect(html_language(mail)).to eq("it")

      html, text = parts(mail).values_at(:html, :text)
      expect(html).to include("<h1>Hai 2 messaggi in attesa</h1>")
      expect(html.squish).to include(
        "<strong>author@example.com</strong> ha preparato dei messaggi cifrati per te su #{app_name}. " \
        "1 messaggio è già disponibile e 1 lo sarà più avanti."
      )
      expect(html).to include(">Leggi il tuo messaggio</a>")
      expect(html).to include("<li><strong>Per dopo</strong> &mdash; 10 gennaio 2027</li>")

      expect(text).to start_with("Hai 2 messaggi in attesa su #{app_name}\n")
      expect(text).to include("1 messaggio è già disponibile e 1 lo sarà più avanti.")
      expect(text).to include("Leggi qui il tuo messaggio:\n#{delivery_url(token: raw_token)}")
      expect(text).to include("MESSAGGI CON CONSEGNA POSTICIPATA\nIl messaggio seguente sarà disponibile alla data indicata:")
      expect(text).to include("- Per dopo — 10 gennaio 2027")
      expect(text).to include("TI SERVIRÀ LA TUA PASSPHRASE\n")
      expect(text).to include("i messaggi non possono essere recuperati.")
    end

    it "says the same as before in English, dates included" do
      recipient.update!(locale: "en")
      delayed.message.update!(label: "")

      mail = RecipientMailer.delivery(recipient, raw_token, 1, [ delayed ])

      expect(mail.subject).to eq("You have 2 messages waiting on #{app_name}")
      html, text = parts(mail).values_at(:html, :text)
      expect(html.squish).to include(
        "<strong>author@example.com</strong> prepared encrypted messages for you on #{app_name}. " \
        "1 message is available now, and 1 will become available later."
      )
      expect(html).to include(">Read Your Message</a>")
      expect(html).to include("<li><strong>Untitled message</strong> &mdash; January 10, 2027</li>")
      expect(text).to include("Read your message here:\n")
      expect(text).to include("MESSAGES WITH DELAYED DELIVERY\nThe following message will become available on the dates shown:")
      expect(text).to include("- Untitled message — January 10, 2027")
      expect(text).to include("YOU'LL NEED YOUR PASSPHRASE\nTo decrypt and read these messages,")
    end

    it "speaks of one message in Italian" do
      mail = RecipientMailer.delivery(recipient, raw_token, 0, [ delayed ])

      expect(mail.subject).to eq("Hai 1 messaggio in attesa su #{app_name}")
      expect(mail.text_part.decoded).to include(
        "Questo messaggio ha una consegna posticipata e sarà disponibile più avanti."
      )
      expect(mail.text_part.decoded).to include("Vedi qui i dettagli:\n")
      expect(mail.html_part.decoded).to include(">Vedi i dettagli</a>")
    end
  end

  describe "TrustedContactMailer#ping" do
    let(:contact) { create(:trusted_contact, user: author, locale: "it") }
    let(:mail) { TrustedContactMailer.ping(contact, raw_token) }

    it "is in Italian for an Italian contact, subject and both parts" do
      expect(mail.subject).to eq("Conferma che author@example.com sta bene")
      expect(html_language(mail)).to eq("it")

      html, text = parts(mail).values_at(:html, :text)
      expect(html).to include("<strong>author@example.com</strong> ti ha indicato come persona di fiducia su #{app_name}.")
      expect(html).to include(">Confermo che sta bene</a>")
      expect(text).to start_with("Conferma che author@example.com sta bene\n")
      expect(text).to include("Conferma qui:\n#{trusted_contact_url(token: raw_token)}")
      expect(text).to include("Non potrai leggere nessun messaggio né accedere all'account.")
    end

    it "stays in English for an English contact" do
      contact.update!(locale: "en")

      expect(mail.subject).to eq("Confirm author@example.com is safe")
      expect(mail.text_part.decoded).to include("You are listed as a Trusted Contact for author@example.com on #{app_name}.")
    end
  end

  describe "emails to the owner" do
    let(:recipient) { create(:recipient, :accepted, user: author, locale: "it", name: "Anna") }
    let(:contact) { create(:trusted_contact, user: author, locale: "it", paused_until: Time.utc(2026, 12, 20, 8)) }

    it "are in English even when the recipient or the contact is Italian and Italian is current" do
      I18n.with_locale(:it) do
        notices = [
          RecipientMailer.accepted_notice(recipient),
          TrustedContactMailer.ping_notice(author, contact),
          TrustedContactMailer.confirmation_notice(author, contact),
          CheckinMailer.delivery_notice(author, [ recipient.email ])
        ]

        expect(notices.map(&:subject)).to eq([
          "Anna accepted your invite on #{app_name}",
          "Trusted Contact ping sent",
          "Trusted Contact confirmed you're okay",
          "Your #{app_name} messages were delivered to recipients"
        ])
        notices.each { |mail| expect(html_language(mail)).to eq("en") }
        expect(notices.third.text_part.decoded).to include("December 20, 2026")
      end
    end

    # A mail job keeps the locale of the request that enqueued it: the
    # invite page enqueues this one while answering in the recipient's.
    it "are in English when enqueued while Italian is current" do
      ActionMailer::Base.deliveries.clear
      perform_enqueued_jobs do
        I18n.with_locale(:it) { RecipientMailer.accepted_notice(recipient).deliver_later }
      end

      mail = ActionMailer::Base.deliveries.sole
      expect(mail.subject).to eq("Anna accepted your invite on #{app_name}")
      expect(html_language(mail)).to eq("en")
    end
  end
end
