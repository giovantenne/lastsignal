# frozen_string_literal: true

# Tokens that grant access (login, check-in, invite, delivery, trusted contact)
# must not reach the logs. Parameter filtering does not cover these two places.

# 1. Mail jobs receive the raw token as an argument, and Active Job logs the
#    arguments of every job it enqueues and performs.
Rails.application.config.after_initialize do
  ActionMailer::MailDeliveryJob.log_arguments = false
end

# 2. The request line logs the URL path, which carries the token.
require "rails/rack/logger"

module RedactedRequestLine
  private

  def started_request_message(request)
    message = super
    path = request.filtered_path
    redacted = LogRedaction.path(path)
    redacted == path ? message : message.sub(path) { redacted }
  end
end

Rails::Rack::Logger.prepend(RedactedRequestLine)
