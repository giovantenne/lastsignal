module ApplicationHelper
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
