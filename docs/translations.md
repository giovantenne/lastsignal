# Translations

Recipients and trusted contacts read their emails and pages in the language the owner chose for each of them. Everything the owner sees is in English. Today the languages are English and Italian.

## What is translated

The invite, key update, delivery and trusted contact pages, the texts their scripts show, and the emails that go with them: the invite, the key update request, the delivery and the trusted contact's request. Answers to links that identify no one, and the owner's pages and emails, stay in English.

## Adding a language

1. Copy `config/locales/en.yml` to `config/locales/<code>.yml` (for example `es.yml`), change the top key from `en:` to the code, and translate every text. Keep each `%{name}`: the app puts a name, an address, a number or a date there. Set `language_name` to the language's name in itself ("Español").
2. Write out what Rails gives English only, the month and day names (`date.*`) and the words that join lists (`support.array.*`); `config/locales/it.yml` shows them.
3. Add the code to `config.i18n.available_locales` in `config/application.rb`.

The language then appears in the owner's forms. `spec/i18n/locale_files_spec.rb` checks that the file has every key of the English one and the same placeholders, that each language is loaded from its own file only, and that no text contains markup, a web or email address, or an invisible character: anything a text needs of that kind comes in through a placeholder. An abbreviation that looks like an address to the check ("p.ej.") goes in the list `ABBREVIATIONS` in that spec, in the same pull request.

Plural forms are `one` and `other`, as in English. A language that needs more (Polish, Russian, Czech, Arabic) needs plural rules in the app first: ask in an issue before translating.

Write plainly and address the reader directly (informal where the language has the choice). The reader may never have seen the app and may be reading at a hard moment. Where a sentence is about the passphrase, the links or what the server can see, keep the exact meaning of the English, even at the cost of elegance.

## Review

A new language is merged when:

- a second native speaker, not the translator, has read the whole file in the pull request, with care for the security texts (the passphrase, the warnings about links and about never sending the passphrase to anyone);
- the maintainer has compared a translation back into English with the original, for the meaning of those texts;
- the checks pass.

## When an English text changes

A translation that is merely out of date does not fail anything. So when the meaning of an English text changes, its key changes too: every language then lacks the new key, the checks fail, and the pull request that changes the text updates each language or asks its translators.
