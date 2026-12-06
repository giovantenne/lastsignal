# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Session lifetime", type: :request do
  let(:user) { create(:user) }

  def expect_signed_in
    get dashboard_path
    expect(response).to have_http_status(:ok)
  end

  def expect_signed_out
    get dashboard_path
    expect(response).to redirect_to(login_path)
  end

  it "keeps a session that is in use for 30 days" do
    sign_in_as(user)

    travel_to(6.days.from_now) { expect_signed_in }
    travel_to(12.days.from_now) { expect_signed_in }
    travel_to(18.days.from_now) { expect_signed_in }
    travel_to(24.days.from_now) { expect_signed_in }
    travel_to(30.days.from_now - 1.minute) { expect_signed_in }
  end

  it "ends a session 30 days after the sign-in, however much it was used" do
    sign_in_as(user)

    (6..30).step(6) { |days| travel_to(days.days.from_now - 1.minute) { expect_signed_in } }

    travel_to(30.days.from_now + 1.minute) do
      expect_signed_out
      expect(session[:user_id]).to be_nil
    end
  end

  it "does not let an ended session change anything" do
    sign_in_as(user)

    travel_to(31.days.from_now) do
      expect {
        post regenerate_recovery_code_account_path
      }.not_to change { user.reload.recovery_code_digest }

      expect(response).to redirect_to(login_path)
    end
  end

  it "starts the 30 days again at the next sign-in" do
    sign_in_as(user)

    travel_to(31.days.from_now) do
      expect_signed_out
      sign_in_as(user)
      expect_signed_in
    end
  end

  # Leaving the delivered state takes the recovery code so that the mailbox
  # is not enough. A session from before the delivery is not enough either.
  describe "across a delivery" do
    let(:user) { create(:user, :in_cooldown) }

    it "ends a session that was opened before the messages were delivered" do
      travel_to(1.hour.ago) { sign_in_as(user) }
      user.update!(state: :cooldown)
      expect_signed_in

      user.mark_delivered!

      expect_signed_out
    end

    it "accepts a sign-in made after the delivery" do
      user.mark_delivered!

      travel_to(1.minute.from_now) do
        sign_in_as(user)
        expect_signed_in
      end
    end

    it "does not end a session of an account that was reset after an earlier delivery" do
      user.mark_delivered!

      travel_to(1.minute.from_now) do
        sign_in_as(user)
        code = user.generate_recovery_code!
        post reset_after_delivery_account_path, params: { recovery_code: code }
        expect(user.reload).to be_active
        expect_signed_in
      end
    end
  end
end
