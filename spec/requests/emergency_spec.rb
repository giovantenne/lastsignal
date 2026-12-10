# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Emergency", type: :request do
  describe "GET /emergency" do
    it "renders the emergency stop form" do
      get emergency_path
      expect(response).to have_http_status(:ok)
      expect(response.headers["Cache-Control"]).to include("no-store")
      expect(response.body).to include("Emergency Stop")
      expect(response.body).to include("recovery_code")
    end
  end

  describe "POST /emergency" do
    let(:user) { create(:user, :in_cooldown) }
    # Generate recovery code AFTER user creation to get the current code
    let(:recovery_code) { user.generate_recovery_code! }

    context "with valid email and recovery code" do
      it "stops message delivery and sets paused state" do
        post emergency_path, params: { email: user.email, recovery_code: recovery_code }
        expect(response).to have_http_status(:ok)
        expect(response.body).to include("Emergency Stop Successful")
        expect(user.reload.state).to eq("paused")
      end

      it "invalidates the old recovery code" do
        post emergency_path, params: { email: user.email, recovery_code: recovery_code }
        expect(user.reload.verify_recovery_code(recovery_code)).to be false
      end

      it "creates an audit log" do
        expect {
          post emergency_path, params: { email: user.email, recovery_code: recovery_code }
        }.to change(AuditLog.for_action("emergency_stop"), :count).by(1)

        expect(AuditLog.for_action("emergency_stop").last.user).to eq(user)
      end

      it "works with code without dashes" do
        code_without_dashes = recovery_code.delete("-")
        post emergency_path, params: { email: user.email, recovery_code: code_without_dashes }
        expect(response).to have_http_status(:ok)
        expect(user.reload.state).to eq("paused")
      end

      it "works with lowercase code" do
        post emergency_path, params: { email: user.email, recovery_code: recovery_code.downcase }
        expect(response).to have_http_status(:ok)
        expect(user.reload.state).to eq("paused")
      end
    end

    context "with invalid recovery code" do
      before { recovery_code } # ensure user is created and has a code

      it "shows an error" do
        post emergency_path, params: { email: user.email, recovery_code: "WRONG-CODE-1234-5678" }
        expect(response).to have_http_status(:unprocessable_content)
        expect(response.body).to include("Invalid email or recovery code")
      end

      it "does not change user state" do
        post emergency_path, params: { email: user.email, recovery_code: "WRONG-CODE-1234-5678" }
        expect(user.reload.state).to eq("cooldown")
      end
    end

    context "with non-existent email" do
      it "shows a generic error (prevents enumeration)" do
        post emergency_path, params: { email: "nonexistent@example.com", recovery_code: "XXXX-XXXX-XXXX-XXXX" }
        expect(response).to have_http_status(:unprocessable_content)
        expect(response.body).to include("Invalid email or recovery code")
      end
    end

    context "with missing parameters" do
      it "shows an error when email is missing" do
        post emergency_path, params: { recovery_code: "XXXX-XXXX-XXXX-XXXX" }
        expect(response).to have_http_status(:unprocessable_content)
        expect(response.body).to include("Please enter both")
      end

      it "shows an error when recovery code is missing" do
        post emergency_path, params: { email: "test@example.com" }
        expect(response).to have_http_status(:unprocessable_content)
        expect(response.body).to include("Please enter both")
      end
    end

    # The emergency stop replaces the code and shows the new one at the next
    # sign-in. A delivered account is shown none, so its code must not change.
    context "when messages are already delivered" do
      let(:user) { create(:user, :delivered) }

      it "says so and stops nothing" do
        post emergency_path, params: { email: user.email, recovery_code: recovery_code }

        expect(response).to have_http_status(:unprocessable_content)
        expect(response.body).to include("already been delivered")
        expect(response.body).not_to include("Emergency Stop Successful")
        expect(user.reload).to be_delivered
      end

      it "keeps the recovery code, which still resets the account" do
        recovery_code

        expect {
          post emergency_path, params: { email: user.email, recovery_code: recovery_code }
        }.not_to change { user.reload.recovery_code_digest }

        sign_in_as(user)
        post reset_after_delivery_account_path, params: { recovery_code: recovery_code }
        expect(user.reload).to be_active
      end

      it "writes no emergency stop to the audit log" do
        recovery_code

        expect {
          post emergency_path, params: { email: user.email, recovery_code: recovery_code }
        }.not_to change(AuditLog.for_action("emergency_stop"), :count)
      end

      # Between loading the account and stopping it, the periodic job may
      # decide the delivery. The owner must not be told that it was stopped,
      # nor lose the code that resets the account.
      it "records the state the stop found the account in" do
        cooldown_user = create(:user, :in_cooldown)
        code = cooldown_user.generate_recovery_code!

        post emergency_path, params: { email: cooldown_user.email, recovery_code: code }

        expect(cooldown_user.reload).to be_paused
        expect(AuditLog.for_action("emergency_stop").where(user: cooldown_user).sole.metadata).to eq("state_before" => "cooldown")
      end

      it "says so when the delivery is decided while the request is being handled" do
        cooldown_user = create(:user, :in_cooldown)
        code = cooldown_user.generate_recovery_code!
        allow(User).to receive(:find_by).and_wrap_original do |find_by, *args, **kwargs|
          find_by.call(*args, **kwargs).tap do |found|
            User.where(id: found.id).update_all(state: "delivered", delivered_at: Time.current) if found && kwargs.key?(:email)
          end
        end

        expect {
          post emergency_path, params: { email: cooldown_user.email, recovery_code: code }
        }.not_to change(AuditLog.for_action("emergency_stop"), :count)

        expect(response).to have_http_status(:unprocessable_content)
        expect(response.body).to include("already been delivered")
        expect(response.body).not_to include("Emergency Stop Successful")
        expect(cooldown_user.reload).to be_delivered
        expect(cooldown_user.verify_recovery_code(code)).to be true
      end

      it "answers a wrong code as for any other account" do
        recovery_code

        post emergency_path, params: { email: user.email, recovery_code: "WRONG-CODE-1234-5678" }

        expect(response.body).to include("Invalid email or recovery code")
        expect(response.body).not_to include("already been delivered")
      end
    end

    context "when user is already active" do
      let(:active_user) { create(:user, state: "active") }
      let(:active_recovery_code) { active_user.generate_recovery_code! }

      it "still accepts the code and resets check-in" do
        # Even if already active, using recovery code should work
        # (in case user wants to reset their check-in timer)
        post emergency_path, params: { email: active_user.email, recovery_code: active_recovery_code }
        # Should show success since code was valid, even though state didn't change
        expect(response).to have_http_status(:ok)
      end
    end
  end
end
