# frozen_string_literal: true

# The language someone the owner adds (a recipient, the trusted contact)
# reads their emails and pages in. The owner chooses it; it changes nothing
# else, so a new choice applies to the next email and the next page.
module HasLocale
  extend ActiveSupport::Concern

  included do
    # Checked when it changes: a stored language that is no longer
    # available falls back to the default (i18n_locale) and must not stop
    # the saves the periodic job and the person's own links make.
    validates :locale, inclusion: { in: ->(_record) { I18n.available_locales.map(&:to_s) } },
                       if: :will_save_change_to_locale?
  end

  # The locale to render in: the chosen one, or the default if it is no
  # longer available.
  def i18n_locale
    available = I18n.available_locales.map(&:to_s)
    available.include?(locale.to_s) ? locale.to_sym : I18n.default_locale
  end
end
