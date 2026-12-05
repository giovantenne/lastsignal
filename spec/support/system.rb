# frozen_string_literal: true

require "capybara/cuprite"

# System specs drive a real headless Chrome through Cuprite, which talks to
# the browser over the DevTools protocol: no chromedriver and nothing is
# downloaded at test time. Chrome is looked up on the PATH (google-chrome,
# chromium, ...); set BROWSER_PATH to pick a specific binary.
#
# The pages run exactly as in production: the real libsodium WebAssembly
# served from vendor/javascript and the real content security policy, which
# outside development is nonce-based with 'strict-dynamic'.
module SystemSpecBrowser
  # Argon2id with the production parameters (256 MiB) keeps the page busy
  # for a few seconds while Capybara waits on it.
  TIMEOUT = 60

  TAILWIND_CSS = Rails.root.join("app/assets/builds/tailwind.css")

  def self.driver_options
    browser_options = {}
    # GitHub runners: Chrome's sandbox depends on the kernel's user namespace
    # policy there. The browser only ever loads the local test server.
    browser_options["no-sandbox"] = nil if ENV["CI"].present?

    {
      timeout: TIMEOUT,
      process_timeout: 30,
      js_errors: true,
      browser_options: browser_options
    }
  end

  # Capybara decides what is visible from the computed style, and the pages
  # hide and show their steps with Tailwind's `hidden` class, so the
  # stylesheet has to exist. It is a build artifact, not checked in.
  def self.ensure_stylesheet!
    return if TAILWIND_CSS.exist?

    system(Rails.root.join("bin/rails").to_s, "tailwindcss:build", exception: true)
  end

  # Chrome reports every content security policy violation to the console,
  # which Ferrum keeps across page loads, so this also catches violations on
  # a page the flow has already left (the message form redirects). Uncaught
  # page errors, such as libsodium aborting on a refused WebAssembly
  # compilation, fail the example on their own (js_errors).
  def expect_no_csp_violations
    violations = page.driver.browser.console.map(&:text).grep(/Content Security Policy/)
    expect(violations).to eq([])
  end
end

RSpec.configure do |config|
  config.include SystemSpecBrowser, type: :system

  config.before(:each, type: :system) do
    SystemSpecBrowser.ensure_stylesheet!
    driven_by :cuprite, screen_size: [ 1280, 1000 ], options: SystemSpecBrowser.driver_options
    Capybara.default_max_wait_time = SystemSpecBrowser::TIMEOUT
    page.driver.browser.console.clear
  end
end
