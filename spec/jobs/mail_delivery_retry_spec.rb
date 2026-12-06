# frozen_string_literal: true

require "rails_helper"
require "net/smtp"
require "mail"

# config/initializers/mail_delivery.rb
RSpec.describe "Mail that could not be sent", type: :job do
  include ActiveJob::TestHelper

  let(:recipient) { create(:recipient, :accepted) }
  let(:mail) { RecipientMailer.delivery(recipient, "raw-token", 1, []) }

  def fail_sending_with(error)
    allow_any_instance_of(Mail::Message).to receive(:deliver).and_raise(error)
  end

  def waits_in_seconds
    enqueued_jobs.map { |job| (job[:at] - Time.current.to_f).round if job[:at] }
  end

  [ Errno::ECONNREFUSED, Net::SMTPAuthenticationError.new("535 refused"), Net::ReadTimeout, SocketError ].each do |error|
    it "is tried again after #{error.is_a?(Class) ? error : error.class}" do
      fail_sending_with(error)
      mail.deliver_later

      freeze_time do
        expect { perform_enqueued_jobs }.not_to raise_error

        expect(enqueued_jobs.size).to eq(1)
        expect(enqueued_jobs.first["job_class"]).to eq("ActionMailer::MailDeliveryJob")
        expect(enqueued_jobs.first["executions"]).to eq(1)
        expect(waits_in_seconds.first).to be_between(3, 4)
      end
    end
  end

  it "is sent by a later try, with the same link" do
    calls = 0
    allow_any_instance_of(Mail::Message).to receive(:deliver).and_wrap_original do |original|
      calls += 1
      raise Errno::ECONNREFUSED if calls < 3

      original.call
    end
    mail.deliver_later

    3.times { perform_enqueued_jobs }

    expect(enqueued_jobs).to be_empty
    expect(ActionMailer::Base.deliveries.size).to eq(1)
    expect(ActionMailer::Base.deliveries.last.to).to eq([ recipient.email ])
    expect(ActionMailer::Base.deliveries.last.body.encoded).to include("raw-token")
  end

  it "waits longer each time, up to six hours, for about a week" do
    waits = (1...MAIL_RETRY_ATTEMPTS).map { |executions| [ (executions**4) + 2, MAIL_RETRY_LONGEST_WAIT.to_i ].min }

    expect(waits.first).to eq(3)
    expect(waits.max).to eq(6.hours.to_i)
    expect(waits).to eq(waits.sort)
    expect(waits.sum).to be_between(7.days.to_i, 8.days.to_i)
  end

  it "stays failed once the tries are used up" do
    fail_sending_with(Errno::ECONNREFUSED)
    mail.deliver_later

    (MAIL_RETRY_ATTEMPTS - 1).times { perform_enqueued_jobs }
    expect(enqueued_jobs.size).to eq(1)

    expect { perform_enqueued_jobs }.to raise_error(Errno::ECONNREFUSED)
    expect(enqueued_jobs).to be_empty
  end

  it "is dropped when the recipient no longer exists" do
    mail.deliver_later
    recipient.destroy!

    expect { perform_enqueued_jobs }.not_to raise_error
    expect(enqueued_jobs).to be_empty
    expect(ActionMailer::Base.deliveries).to be_empty
  end
end
