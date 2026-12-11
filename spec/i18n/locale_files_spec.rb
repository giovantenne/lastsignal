# frozen_string_literal: true

require "rails_helper"

# Every language has every text: a key missing from one file would show the
# English text instead (config.i18n.fallbacks) without failing anything else.
RSpec.describe "Locale files" do
  # Rails has these for English only; the other files write them out, since
  # the app adds no translation gem.
  let(:provided_by_rails_for_english) do
    %w[
      date.abbr_day_names date.day_names date.abbr_month_names date.month_names
      support.array.words_connector support.array.two_words_connector support.array.last_word_connector
    ]
  end

  let(:other_locales) { I18n.available_locales - [ :en ] }

  def translations(locale)
    YAML.load_file(Rails.root.join("config/locales/#{locale}.yml")).fetch(locale.to_s)
  end

  # "a.b.c" => value, for every leaf; a list (day names) is one leaf.
  def flatten(hash, prefix = nil)
    hash.each_with_object({}) do |(key, value), flat|
      path = [ prefix, key ].compact.join(".")
      value.is_a?(Hash) ? flat.merge!(flatten(value, path)) : flat[path] = value
    end
  end

  def placeholders(text)
    text.to_s.scan(/%\{(\w+)\}/).flatten.uniq.sort
  end

  it "has a file for every available locale" do
    I18n.available_locales.each do |locale|
      expect(Rails.root.join("config/locales/#{locale}.yml")).to exist
    end
  end

  it "has the same keys in every language" do
    english = flatten(translations(:en)).keys

    other_locales.each do |locale|
      keys = flatten(translations(locale)).keys - provided_by_rails_for_english
      expect(keys).to match_array(english), "config/locales/#{locale}.yml: " \
        "missing #{(english - keys).inspect}, extra #{(keys - english).inspect}"
    end
  end

  it "uses the placeholders of each English text" do
    english = flatten(translations(:en))

    other_locales.each do |locale|
      flatten(translations(locale)).slice(*english.keys).each do |key, text|
        expect(placeholders(text)).to eq(placeholders(english[key])), "#{locale}.#{key}"
      end
    end
  end

  # Texts are inserted into pages and emails, those of "_html" keys without
  # escaping: a translation that added a link, markup or an address could put
  # a phishing link in the email that asks for a passphrase. No English text
  # has any of these, so no translation may have them either; anything the
  # page needs (an address, a name, a link) comes in through a placeholder.
  MARKUP_OR_ADDRESS = {
    "markup" => /[<>]|&[#\w]+;/,
    "a web address" => %r{://|\bwww\.|\b[\p{L}\d-]+\.[\p{L}]{2,}\b}i,
    "an email address" => /[^\s@]@[^\s@]/
  }.freeze

  it "has no markup, web address or email address that the English text does not have" do
    english = flatten(translations(:en))

    I18n.available_locales.each do |locale|
      flatten(translations(locale)).each do |key, text|
        Array(text).each do |value|
          MARKUP_OR_ADDRESS.each do |what, pattern|
            next if Array(english[key]).any? { |source| source.to_s.match?(pattern) }

            expect(value.to_s).not_to match(pattern), "#{locale}.#{key} contains #{what}: #{value.inspect}"
          end
        end
      end
    end
  end

  it "has no markup, web address or email address in any English text, so the rule above holds" do
    flatten(translations(:en)).each do |key, text|
      MARKUP_OR_ADDRESS.each do |what, pattern|
        expect(Array(text).join(" ")).not_to match(pattern), "en.#{key} contains #{what}"
      end
    end
  end

  it "writes out what Rails gives English, and only that" do
    other_locales.each do |locale|
      provided_by_rails_for_english.each do |key|
        expect(I18n.exists?(key, :en)).to be(true), key
        expect(flatten(translations(locale))).to have_key(key), "#{locale}.#{key}"
      end
    end
  end
end
