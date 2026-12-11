# frozen_string_literal: true

require "rails_helper"

# The language of a recipient's or the trusted contact's emails and pages
# (HasLocale).
RSpec.describe HasLocale do
  shared_examples "a language choice" do
    it "is English unless the owner chooses otherwise" do
      expect(record.locale).to eq("en")
      expect(record.i18n_locale).to eq(:en)
    end

    it "takes every available language" do
      I18n.available_locales.each do |locale|
        record.locale = locale.to_s
        expect(record).to be_valid
      end
      expect(record.i18n_locale).to eq(I18n.available_locales.last)
    end

    it "refuses a language that is not available, or none" do
      [ "xx", "", nil, "IT" ].each do |locale|
        record.locale = locale
        expect(record).not_to be_valid
        expect(record.errors[:locale]).to be_present
      end
    end

    it "is stored" do
      record.update!(locale: "it")
      expect(record.reload.locale).to eq("it")
      expect(record.i18n_locale).to eq(:it)
    end

    # A language later taken out of the app.
    it "falls back to English for a stored language that is no longer available" do
      record.update_column(:locale, "xx")
      expect(record.reload.i18n_locale).to eq(:en)
    end

    it "still saves with a stored language that is no longer available, and refuses another unavailable one" do
      record.update_column(:locale, "xx")

      expect { record.reload.update!(name: "Another name") }.not_to raise_error
      expect(record.update(locale: "yy")).to be(false)
    end
  end

  describe Recipient do
    let(:record) { create(:recipient) }

    it_behaves_like "a language choice"
  end

  describe TrustedContact do
    let(:record) { create(:trusted_contact) }

    it_behaves_like "a language choice"
  end
end
