# frozen_string_literal: true

# For the pages a link in an email opens for a recipient or the trusted
# contact. Each request starts in the default locale; once the token in the
# link identifies the person, the action switches to their language with
# speak_to, which also applies to the flash it sets before redirecting. A
# link that identifies no one is answered in the default locale.
module PersonLocale
  extend ActiveSupport::Concern

  included do
    around_action :start_in_default_locale
  end

  private

  def start_in_default_locale(&)
    I18n.with_locale(I18n.default_locale, &)
  end

  # Inside start_in_default_locale, which restores the locale afterwards.
  def speak_to(person)
    I18n.locale = person.i18n_locale
  end
end
