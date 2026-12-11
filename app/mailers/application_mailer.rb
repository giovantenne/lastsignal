# frozen_string_literal: true

class ApplicationMailer < ActionMailer::Base
  default from: -> { "#{AppConfig.smtp_from_name} <#{AppConfig.smtp_from_email}>" }
  layout "mailer"

  # Emails are in English unless the method renders one in the language of
  # the person it goes to (in_locale_of). A mail job keeps the locale of the
  # request that enqueued it, which may be a recipient's.
  around_action :render_in_default_locale

  private

  def render_in_default_locale(&)
    I18n.with_locale(I18n.default_locale, &)
  end

  # Renders the email (call mail inside the block), subject included, in the
  # language of the recipient or trusted contact it goes to.
  def in_locale_of(person, &)
    I18n.with_locale(person.i18n_locale, &)
  end
end
