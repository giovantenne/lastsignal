# frozen_string_literal: true

# Collects what the Rails logger writes while the block runs, at the level
# production uses by default. (At debug level Action Mailer logs whole emails,
# links included: that is what the level is for.)
module LogCapture
  def capture_log(level: :info)
    io = StringIO.new
    logger = ActiveSupport::Logger.new(io, level: level)
    Rails.logger.broadcast_to(logger)
    yield
    io.string
  ensure
    Rails.logger.stop_broadcasting_to(logger)
  end
end

RSpec.configure do |config|
  config.include LogCapture
end
