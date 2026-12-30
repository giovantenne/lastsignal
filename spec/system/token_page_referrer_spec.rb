# frozen_string_literal: true

require "rails_helper"

# The pages reached through a link have the token in their URL. Whatever
# such a page asks the server for (stylesheet, scripts, the WebAssembly, the
# request that submits its form) must not carry that URL in its Referer
# header, which a reverse proxy writes to its access log.
#
# The policy that ensures it, "strict-origin", must also leave the pages
# working. "no-referrer" would not: with it Chrome sends "Origin: null" on a
# form the browser submits itself, and Rails' forgery protection refuses the
# request. (Requests made with fetch keep their origin, so the pages that
# submit that way would not notice.) Forgery protection is off in the test
# environment, so these examples turn it on.
RSpec.describe "Token pages and the Referer header", type: :system do
  around do |example|
    original = ActionController::Base.allow_forgery_protection
    ActionController::Base.allow_forgery_protection = true
    example.run
  ensure
    ActionController::Base.allow_forgery_protection = original
  end

  # Every request the browser has made since the traffic was cleared.
  def requests_made
    page.driver.browser.network.traffic.filter_map(&:request)
  end

  def referer_of(request)
    request.headers.find { |name, _| name.casecmp?("referer") }&.last
  end

  def referers
    requests_made.filter_map { |request| referer_of(request) }
  end

  def origin
    uri = URI(page.current_url)
    "#{uri.scheme}://#{uri.host}:#{uri.port}/"
  end

  def submissions_to(path)
    requests_made.select { |request| request.method == "POST" && URI(request.url).path == path }
  end

  # The page's own requests were seen, they said where they came from, and
  # none named the token. The page was served with forgery protection on:
  # Rails renders the meta tag of its token only then.
  def expect_no_token_in_referers(raw_token)
    expect(page).to have_css("meta[name='csrf-token']", visible: :all)
    expect(requests_made.map(&:url).join("\n")).to include("/assets/")
    expect(referers).to include(origin)
    expect(referers.join("\n")).not_to include(raw_token)
  end

  it "accepts an invite without sending the token as Referer" do
    recipient, raw_token = invite_recipient(create(:user), email: "anna@example.com")

    page.driver.browser.network.clear_traffic
    key = accept_invite(recipient, raw_token, passphrase: "anna's passphrase, long enough")

    expect(key.key_version).to eq(RecipientKey::CURRENT_KEY_VERSION)
    expect(recipient.reload).to be_accepted
    expect(page.response_headers["Referrer-Policy"]).to eq("strict-origin")
    expect_no_token_in_referers(raw_token)
    expect(referers.uniq).to eq([ origin ])
    expect(referer_of(submissions_to(accept_invite_path(token: raw_token)).sole)).to eq(origin)
  end

  it "updates a key without sending the token as Referer" do
    data, _author, carla = load_stored_message("v1_crypto_box_seal")
    raw_token = carla.generate_key_update_token!

    open_key_update(raw_token)
    submit_key_update(passphrase: data.fetch("passphrase"))
    expect_key_updated

    expect(carla.recipient_key.reload.key_version).to eq(RecipientKey::CURRENT_KEY_VERSION)
    expect(page.response_headers["Referrer-Policy"]).to eq("strict-origin")
    expect_no_token_in_referers(raw_token)
    expect(referers.uniq).to eq([ origin ])
    expect(referer_of(submissions_to(key_update_path(token: raw_token)).sole)).to eq(origin)
  end

  it "opens a delivery without sending the token as Referer" do
    data, author, carla = load_stored_message("v1_crypto_box_seal")
    raw_token = deliver_messages(author).fetch(carla.email)

    page.driver.browser.network.clear_traffic
    open_delivery(raw_token)
    decrypt_delivery(passphrase: data.fetch("passphrase"))
    expect_decrypted_messages(data.fetch("plaintext"))

    expect(page.response_headers["Referrer-Policy"]).to eq("strict-origin")
    expect_no_token_in_referers(raw_token)
    expect(referers.uniq).to eq([ origin ])
    payload = requests_made.select { |request| URI(request.url).path == delivery_payload_path(token: raw_token) }
    expect(referer_of(payload.sole)).to eq(origin)
  end

  # The submission a stricter policy would break: without Turbo (a script
  # that did not load) the browser submits the form itself.
  it "confirms a check-in the browser submits itself, without sending the token as Referer" do
    raw_token = SecureRandom.urlsafe_base64(32)
    user = create(:user, checkin_token_digest: Digest::SHA256.hexdigest(raw_token), last_checkin_attempt_at: 1.hour.ago)

    page.driver.browser.network.clear_traffic
    visit confirm_checkin_path(token: raw_token)
    expect(page).to have_button("Confirm check-in")
    expect(page.response_headers["Referrer-Policy"]).to eq("strict-origin")
    page.execute_script("document.querySelector('form').submit()")

    expect(page).to have_current_path(checkin_success_path)
    expect(page).to have_text("Check-in confirmed!")
    expect(user.reload.last_checkin_confirmed_at).to be_present
    expect_no_token_in_referers(raw_token)
    expect(referer_of(submissions_to(complete_checkin_path(token: raw_token)).sole)).to eq(origin)
  end

  # A scanner may run the page's scripts too: only the click signs in. A
  # first sign-in answers with the recovery code itself, not a redirect.
  it "signs in on the click and not before, without sending the token as Referer" do
    user = create(:user, :in_cooldown)
    record, raw_token = MagicLinkToken.generate_for(user)

    page.driver.browser.network.clear_traffic
    visit verify_magic_link_path(token: raw_token)
    expect(page).to have_button("Sign in")
    page.driver.browser.network.wait_idle!
    expect(submissions_to(complete_magic_link_path(token: raw_token))).to be_empty
    expect(record.reload).not_to be_used
    expect(user.reload).to be_cooldown

    click_button "Sign in"

    expect(page).to have_text("Save Your Emergency Recovery Code")
    expect(user.reload).to be_active
    expect_no_token_in_referers(raw_token)
    expect(referer_of(submissions_to(complete_magic_link_path(token: raw_token)).sole)).to eq(origin)
  end
end
