# frozen_string_literal: true

# Tokens that grant access (login, check-in, invite, key update, delivery,
# trusted contact) must not reach the logs. Parameter filtering does not cover
# these three places.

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

# 3. A request refused before a controller answers it is logged with an error
#    that quotes what was asked for: 'No route matches [PUT] "/invites/<token>"'
#    for another verb or an extra path segment, "Invalid encoding for
#    parameter: <token>..." for a path that does not decode. Under the token
#    paths such an error is logged without its message.
module RedactedExceptionLog
  QUOTING_THE_REQUEST = [ ActionController::RoutingError, ActionController::BadRequest ].freeze

  private

  def log_error(request, wrapper)
    return super unless LogRedaction.token_path?(request.path) && QUOTING_THE_REQUEST.any? { |error| wrapper.exception.is_a?(error) }

    logger(request)&.error(
      %(#{wrapper.exception_class_name} for #{request.raw_request_method} "#{LogRedaction.path(request.path)}" ) +
      "(message not logged: the path carries a token)"
    )
  end
end

ActionDispatch::DebugExceptions.prepend(RedactedExceptionLog)
