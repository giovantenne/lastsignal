# frozen_string_literal: true

require "rails_helper"

RSpec.describe AccountMailer, type: :mailer do
  describe "#security_notice" do
    let(:user) { create(:user, email: "author@example.com") }
    let(:changed_at) { Time.utc(2026, 3, 14, 9, 26) }
    let(:changes) { [ { kind: "checkins_paused" } ] }
    let(:mail) { described_class.security_notice(user, changes, changed_at) }
    let(:text) { mail.text_part.body.decoded }
    let(:html) { mail.html_part.body.decoded }
    let(:login_url) { Rails.application.routes.url_helpers.login_url(**ActionMailer::Base.default_url_options) }
    let(:emergency_url) { Rails.application.routes.url_helpers.emergency_url(**ActionMailer::Base.default_url_options) }

    def both_parts
      [ text, Nokogiri::HTML.parse(html).text.squish ]
    end

    it "is sent to the author with a plain subject" do
      expect(mail.to).to eq([ "author@example.com" ])
      expect(mail.subject).to eq("Your #{AppConfig.smtp_from_name} account was changed")
    end

    context "when the change counted as a check-in" do
      let(:changes) { [ { kind: "trusted_contact_removed" }, { kind: "checkin_cycle_restarted" } ] }

      it "says so, with the change" do
        both_parts.each do |part|
          expect(part.squish).to include("Your trusted contact was removed.")
          expect(part.squish).to include("saving counted as a check-in: the reminders stopped and a new check-in cycle started.")
        end
      end
    end

    it "renders both HTML and text parts" do
      expect(mail.body.parts.map(&:content_type)).to include(
        "text/plain; charset=UTF-8",
        "text/html; charset=UTF-8"
      )
    end

    it "says when the change was made and what to do if it was not the author" do
      both_parts.each do |part|
        expect(part).to include("March 14, 2026 at 09:26 UTC")
        expect(part).to include("This change was made")
        expect(part).to include("If this wasn't you")
        expect(part).to include("audit log")
        expect(part).to include("emergency stop page")
        expect(part).to include("will never ask you for your passphrase or your recovery code by email")
      end

      expect(text).to include(login_url, emergency_url)
      expect(html).to include(%(href="#{login_url}"), %(href="#{emergency_url}"))
    end

    it "asks for nothing secret and links nowhere but the login and emergency stop pages" do
      links = Nokogiri::HTML.parse(html).css("a").map { |a| a["href"] }
      expect(links).to contain_exactly(login_url, emergency_url)
      expect(mail.body.encoded).not_to match(/reply with|send us|enter your passphrase/i)
    end

    {
      "recovery_code_regenerated" => [
        {},
        "Your recovery code was replaced. The code you saved before no longer works."
      ],
      "external_checkin_token_generated" => [
        {},
        "A new external check-in token was created. Anyone who has it can check in for you. Any earlier token no longer works."
      ],
      "external_checkin_token_revoked" => [
        {},
        "Your external check-in token was revoked. Check-ins sent with it no longer count."
      ],
      "emergency_stop" => [
        {},
        "The emergency stop was used with your recovery code. Check-ins are paused, and that code no longer " \
          "works: you will be shown a new one the next time you sign in."
      ],
      "recipient_removed" => [
        { recipient_name: "Anna" },
        "Your recipient Anna was removed. Nothing will be delivered to them."
      ],
      "trusted_contact_added" => [ {}, "A trusted contact was added." ],
      "trusted_contact_removed" => [ {}, "Your trusted contact was removed." ],
      "checkins_paused" => [
        {},
        "Check-ins were paused. No reminders will be sent and no messages will be delivered until check-ins are resumed."
      ]
    }.each do |kind, (details, sentence)|
      context "for #{kind}" do
        let(:changes) { [ { kind: kind }.merge(details) ] }

        it "describes the change in both parts" do
          both_parts.each { |part| expect(part).to include(sentence) }
        end
      end
    end

    context "when the recovery code was replaced" do
      let(:changes) { [ { kind: "recovery_code_regenerated" } ] }

      it "tells the author to generate a new one" do
        both_parts.each do |part|
          expect(part).to include("Also generate a new recovery code from Account Settings.")
        end
      end
    end

    context "for any other change" do
      it "does not mention a replaced code" do
        both_parts.each { |part| expect(part).not_to include("generate a new recovery code") }
      end
    end

    context "for changed check-in settings" do
      let(:changes) do
        [ {
          kind: "checkin_settings_changed",
          settings: {
            checkin_interval_days: { from: 30, to: 1 },
            checkin_attempts: { from: 3, to: 5 },
            checkin_attempt_interval_days: { from: 7, to: 14 }
          }
        } ]
      end

      it "lists each setting with its old and new value" do
        both_parts.each do |part|
          expect(part).to include("Check-in interval changed from 30 to 1 day.")
          expect(part).to include("Reminder attempts changed from 3 to 5.")
          expect(part).to include("Attempt interval changed from 7 to 14 days.")
          expect(part).to include("These changes were made")
        end
      end
    end

    context "for a changed trusted contact" do
      let(:changes) { [ { kind: "trusted_contact_changed", fields: %w[email pause_duration_days] } ] }

      it "names the fields that changed, not their values" do
        both_parts.each do |part|
          expect(part).to include("Your trusted contact's email address and pause duration were changed.")
        end
      end

      context "with one field" do
        let(:changes) { [ { kind: "trusted_contact_changed", fields: %w[name] } ] }

        it "uses the singular" do
          both_parts.each { |part| expect(part).to include("Your trusted contact's name was changed.") }
        end
      end
    end

    context "for a recipient's changed address" do
      let(:changes) { [ { kind: "recipient_email_changed", recipient_name: "Anna <b>B</b>" } ] }

      it "names the recipient, escaped in the HTML part" do
        expect(text).to include("The email address of your recipient Anna <b>B</b> was changed.")
        expect(html).to include("Anna &lt;b&gt;B&lt;/b&gt;")
        expect(html).not_to include("<b>B</b>")
      end

      context "without a name" do
        let(:changes) { [ { kind: "recipient_email_changed", recipient_name: nil } ] }

        it "does not identify the recipient by address" do
          both_parts.each do |part|
            expect(part).to include("The email address of one of your recipients was changed.")
          end
        end
      end
    end

    context "for several changes at once" do
      let(:changes) do
        [
          { kind: "checkin_settings_changed", settings: { checkin_attempts: { from: 3, to: 4 } } },
          { kind: "trusted_contact_removed" }
        ]
      end

      it "lists them all in one email" do
        both_parts.each do |part|
          expect(part).to include("These changes were made")
          expect(part).to include("Reminder attempts changed from 3 to 4.")
          expect(part).to include("Your trusted contact was removed.")
          expect(part).to include("If you made these changes")
        end
      end
    end

    context "when delivered through a job" do
      let(:changes) do
        [ { kind: "checkin_settings_changed", settings: { checkin_interval_days: { from: 30, to: 60 } } } ]
      end

      it "survives the job arguments' serialization" do
        perform_enqueued_jobs do
          described_class.security_notice(user, changes, changed_at).deliver_later
        end

        delivered = ActionMailer::Base.deliveries.last
        expect(delivered.text_part.body.decoded).to include("Check-in interval changed from 30 to 60 days.")
      end
    end

    it "refuses a change it cannot describe" do
      expect {
        described_class.security_notice(user, [ { kind: "something_else" } ], changed_at).deliver_now
      }.to raise_error(ArgumentError, /unknown change/)
    end
  end
end
