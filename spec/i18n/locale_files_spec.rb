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
  # a phishing link in the email that asks for a passphrase. No text may have
  # any of these; anything a text needs (an address, a name, a link) comes in
  # through a placeholder, filled and escaped by the app.
  MARKUP_OR_ADDRESS = {
    # Tags, and character references, which HTML decodes with or without ";".
    "markup" => /[<>]|&[#\p{L}]/,
    "a web address" => %r{://|\bwww\.|\b[\p{L}\d-]+\.\p{L}{2,}\b|\b\d{1,3}(?:\.\d{1,3}){3}\b}i,
    "an email address" => /[^\s@]@[^\s@]/,
    # Zero-width and direction marks, which can hide any of the above.
    "an invisible character" => /\p{Cf}/
  }.freeze

  # Abbreviations that look like a domain to the pattern above ("p.ej.",
  # "Sig.ra"). A language that needs one adds it here, in the pull request
  # that adds the language, where the reviewer sees it.
  ABBREVIATIONS = %w[].freeze

  def offending(value, pattern)
    text = ABBREVIATIONS.reduce(value.to_s) { |stripped, abbreviation| stripped.gsub(abbreviation, " ") }
    text[pattern]
  end

  it "has no markup, web address, email address or invisible character in any text" do
    I18n.available_locales.each do |locale|
      flatten(translations(locale)).each do |key, text|
        Array(text).each do |value|
          MARKUP_OR_ADDRESS.each do |what, pattern|
            found = offending(value, pattern)
            expect(found).to be_nil, "#{locale}.#{key} contains #{what}: #{found.inspect} in #{value.inspect}. " \
              "Texts may not contain markup, web or email addresses; if it is an abbreviation " \
              "(\"p.ej.\"), add it to ABBREVIATIONS in #{__FILE__}."
          end
        end
      end
    end
  end

  # I18n loads every file under config/locales, and every top-level key of
  # each: a second file, or an "en:" block at the end of another language's
  # file, would replace texts without passing through the checks above.
  it "loads each language from its own file only, and nothing else from the app" do
    # Gems may be installed inside the app (vendor/bundle in CI); their files
    # are not the app's.
    gems = Bundler.bundle_path.to_s
    app_files = I18n.load_path.map(&:to_s).select { |path| path.start_with?(Rails.root.to_s) && !path.start_with?(gems) }
    expected = I18n.available_locales.map { |locale| Rails.root.join("config/locales/#{locale}.yml").to_s }
    expect(app_files).to match_array(expected)

    on_disk = Dir.glob(Rails.root.join("config/locales/**/*")).select { |path| File.file?(path) }
    expect(on_disk).to match_array(expected)

    I18n.available_locales.each do |locale|
      documents = YAML.load_stream(File.read(Rails.root.join("config/locales/#{locale}.yml")))
      expect(documents.size).to eq(1), "config/locales/#{locale}.yml has #{documents.size} documents"
      expect(documents.first.keys).to eq([ locale.to_s ]), "config/locales/#{locale}.yml has #{documents.first.keys.inspect}"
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
