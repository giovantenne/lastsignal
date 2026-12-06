class ApplicationJob < ActiveJob::Base
  # A job enqueued inside a database transaction waits for the commit. The
  # queue is a separate database: a worker could otherwise pick the job up
  # before the change it depends on is visible, and find nothing to do.
  # (Rails does not apply config.active_job.enqueue_after_transaction_commit
  # to every job; it is set per class.) Mail jobs are left as they are: a
  # delivery email queued before its link is stored is better than a link
  # stored with no email queued.
  self.enqueue_after_transaction_commit = true

  # Automatically retry jobs that encountered a deadlock
  # retry_on ActiveRecord::Deadlocked

  # Most jobs are safe to ignore if the underlying records are no longer available
  # discard_on ActiveJob::DeserializationError
end
