module ApplicationHelper
  # Written out in full: Tailwind only generates classes it can find as
  # complete strings in the source.
  STATUS_BADGE_COLORS = {
    "active" => "bg-green-100 text-green-800",
    "grace" => "bg-yellow-100 text-yellow-800",
    "cooldown" => "bg-red-100 text-red-800",
    "delivered" => "bg-gray-100 text-gray-800",
    "paused" => "bg-yellow-100 text-yellow-800"
  }.freeze

  # Pill with the account state, the same on every page.
  def status_badge(user)
    colors = STATUS_BADGE_COLORS.fetch(user.state, "bg-gray-100 text-gray-800")
    tag.span(user.state.capitalize, class: "badge #{colors}")
  end

  # Data attributes for a form that opts out of Turbo and must ask before
  # submitting. Turbo forms use data-turbo-confirm instead.
  def confirm_submit_data(message)
    {
      turbo: false,
      controller: "confirm",
      confirm_message_value: message,
      action: "submit->confirm#ask"
    }
  end
end
