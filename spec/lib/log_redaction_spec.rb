# frozen_string_literal: true

require "rails_helper"

RSpec.describe LogRedaction do
  let(:token) { SecureRandom.urlsafe_base64(32) }

  describe ".path" do
    it "redacts the token of every token link" do
      {
        "/auth/verify/#{token}" => "/auth/verify/[FILTERED]",
        "/checkin/confirm/#{token}" => "/checkin/confirm/[FILTERED]",
        "/invites/#{token}" => "/invites/[FILTERED]",
        "/key_update/#{token}" => "/key_update/[FILTERED]",
        "/delivery/#{token}" => "/delivery/[FILTERED]",
        "/delivery/#{token}/payload" => "/delivery/[FILTERED]/payload",
        "/trusted_contact/#{token}" => "/trusted_contact/[FILTERED]",
        "/trusted_contact/#{token}/confirm" => "/trusted_contact/[FILTERED]/confirm"
      }.each do |path, redacted|
        expect(described_class.path(path)).to eq(redacted)
      end
    end

    it "keeps the query string" do
      expect(described_class.path("/invites/#{token}?utm=mail")).to eq("/invites/[FILTERED]?utm=mail")
    end

    it "leaves other paths alone" do
      %w[/ /auth/login /checkin/success /dashboard /messages/12/edit /invites /up].each do |path|
        expect(described_class.path(path)).to eq(path)
      end
    end

    # Guards new routes: a link that carries a token in its path must be added
    # to LogRedaction::TOKEN_PATH_PREFIXES.
    it "covers every route with a :token segment" do
      token_routes = Rails.application.routes.routes.map { |route| route.path.spec.to_s }
                          .select { |spec| spec.include?(":token") }

      expect(token_routes).not_to be_empty

      token_routes.each do |spec|
        path = spec.sub("(.:format)", "").sub(":token", token)
        expect(described_class.path(path)).not_to include(token), "#{spec} is logged with its token"
      end
    end
  end
end
