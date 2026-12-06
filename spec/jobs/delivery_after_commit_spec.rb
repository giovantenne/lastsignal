# frozen_string_literal: true

require "rails_helper"

# The queue is a separate database, so a job is visible to a worker the
# moment it is enqueued. ProcessCheckinsJob decides a delivery inside a
# transaction: if DeliverMessagesJob reached the queue before the commit, a
# worker could run it while the account still read as not delivered, do
# nothing, and no recipient would ever get a link.
RSpec.describe "Delivery and the transaction that decides it", type: :job do
  # The point is what another connection sees, so the examples must commit.
  self.use_transactional_tests = false

  # Before as well as after: a run that was killed leaves its rows behind.
  def wipe
    [ AuditLog, DeliveryToken, MessageRecipient, Message, RecipientKey, Recipient, User ].each(&:delete_all)
  end

  before { wipe }
  after { wipe }

  let!(:user) do
    create(:user, :in_cooldown, checkin_attempt_interval_hours: 24,
           last_checkin_attempt_at: 2.days.ago, cooldown_warning_sent_at: 2.days.ago)
  end
  let!(:message) { create(:message, :with_recipient, user: user) }

  # What a worker would read, on a connection of its own.
  def state_seen_by_a_worker
    Thread.new { ActiveRecord::Base.connection_pool.with_connection { User.find(user.id).state } }.value
  end

  it "hands the delivery job to the queue once the account is stored as delivered" do
    seen = []
    adapter = ActiveJob::Base.queue_adapter
    allow(adapter).to receive(:enqueue).and_wrap_original do |original, job, *args|
      seen << state_seen_by_a_worker if job.is_a?(DeliverMessagesJob)
      original.call(job, *args)
    end

    ProcessCheckinsJob.perform_now

    expect(seen).to eq([ "delivered" ])
  end

  it "gives every recipient a link when the job runs as soon as it is enqueued" do
    adapter = ActiveJob::Base.queue_adapter
    allow(adapter).to receive(:enqueue).and_wrap_original do |original, job, *args|
      if job.is_a?(DeliverMessagesJob)
        Thread.new { ActiveRecord::Base.connection_pool.with_connection { DeliverMessagesJob.perform_now(user.id) } }.join
      end
      original.call(job, *args)
    end

    ProcessCheckinsJob.perform_now

    expect(user.reload).to be_delivered
    expect(DeliveryToken.active.where(recipient: user.recipients).count).to eq(1)
    expect(user.recipients_awaiting_delivery).to be_empty
  end
end
