# frozen_string_literal: true

require "rails_helper"

RSpec.describe ApplicationHelper, type: :helper do
  describe "#status_badge" do
    it "has a colour for every account state" do
      expect(described_class::STATUS_BADGE_COLORS.keys).to match_array(User.states.keys)
    end

    it "renders the state as a coloured pill" do
      badge = Nokogiri::HTML.fragment(helper.status_badge(build(:user, :in_cooldown))).at_css("span")

      expect(badge.text).to eq("Cooldown")
      expect(badge["class"].split).to include("badge", "bg-red-100", "text-red-800")
    end
  end
end
