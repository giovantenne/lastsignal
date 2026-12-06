# frozen_string_literal: true

# An email that could not be sent is tried again. Without this a mail job that
# fails (the mail server is down, the network is, a login is refused) stays
# failed, and for a delivery email that means a recipient who is never told.
#
# The wait grows from seconds to six hours and the tries stop after about a
# week. A job that still fails then is left among the failed jobs, where it
# can be seen and started again by hand.
MAIL_RETRY_ATTEMPTS = 40
MAIL_RETRY_LONGEST_WAIT = 6.hours

Rails.application.config.after_initialize do
  ActionMailer::MailDeliveryJob.retry_on StandardError,
    attempts: MAIL_RETRY_ATTEMPTS,
    wait: ->(executions) { [ (executions**4) + 2, MAIL_RETRY_LONGEST_WAIT.to_i ].min.seconds }

  # Declared last so that it is matched first: the recipient or the account
  # the email was for no longer exists, and trying again cannot change that.
  ActionMailer::MailDeliveryJob.discard_on ActiveJob::DeserializationError
end
