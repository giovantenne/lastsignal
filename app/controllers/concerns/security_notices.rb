# frozen_string_literal: true

# Emails the author when something that could stop or redirect a delivery is
# changed on their account (AccountMailer#security_notice). Whoever gets into
# the author's mailbox can sign in and make these changes; the notice is how
# the author finds out. Several changes made at once go in one email.
module SecurityNotices
  extend ActiveSupport::Concern

  private

  # user: the emergency stop is used without being signed in.
  def send_security_notice(changes, user: current_user)
    return if changes.empty?

    AccountMailer.security_notice(user, changes, Time.current).deliver_later

    AuditLog.log(
      action: "security_notice_sent",
      user: user,
      actor_type: "system",
      metadata: { changes: changes.map { |change| change[:kind] } },
      request: request
    )
  end
end
