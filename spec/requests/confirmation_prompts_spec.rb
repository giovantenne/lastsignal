# frozen_string_literal: true

require "rails_helper"

# The CSP blocks inline event handlers outside development, so a confirmation
# written as onclick="return confirm(...)" never shows in production.
RSpec.describe "Confirmation prompts", type: :request do
  let(:user) { create(:user, recovery_code_viewed_at: Time.current) }

  def form_for(path)
    Nokogiri::HTML.parse(response.body).at_css("form[action='#{path}']")
  end

  def expect_stimulus_confirm(form, message)
    expect(form["data-turbo"]).to eq("false")
    expect(form["data-controller"]).to eq("confirm")
    expect(form["data-action"]).to eq("submit->confirm#ask")
    expect(form["data-confirm-message-value"]).to eq(message)
  end

  before { sign_in_as(user) }

  it "asks before pausing from the dashboard" do
    get dashboard_path

    expect(form_for(pause_dashboard_path)["data-turbo-confirm"]).to start_with("Pause check-ins?")
  end

  it "asks before pausing from the account page" do
    get account_path

    expect(form_for(pause_dashboard_path)["data-turbo-confirm"]).to start_with("Pause check-ins?")
  end

  it "asks before replacing the recovery code" do
    get account_path

    expect_stimulus_confirm(
      form_for(regenerate_recovery_code_account_path),
      "This will invalidate your current recovery code. Continue?"
    )
  end

  it "asks before rotating an existing external check-in token" do
    user.generate_external_checkin_token!
    get account_path

    expect_stimulus_confirm(
      form_for(generate_external_checkin_token_account_path),
      "Generate a new token? This will invalidate the current one."
    )
  end

  it "does not ask when generating the first external check-in token" do
    get account_path

    form = form_for(generate_external_checkin_token_account_path)
    expect(form["data-turbo"]).to eq("false")
    expect(form["data-controller"]).to be_nil
  end

  it "keeps inline event handlers out of every view" do
    offenders = Dir[Rails.root.join("app/views/**/*.erb")].select do |file|
      File.read(file).match?(/\bon[a-z]+\s*(=\s*["']|:\s*["'(])/)
    end

    expect(offenders.map { |file| Pathname(file).relative_path_from(Rails.root).to_s }).to be_empty
  end
end
