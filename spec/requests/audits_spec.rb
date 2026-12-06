# frozen_string_literal: true

require "rails_helper"
require "csv"

RSpec.describe "Audit log page", type: :request do
  let(:user) { create(:user) }

  # One entry of each kind added for changes that could stop or redirect a
  # delivery, with the metadata the controllers write.
  let!(:new_entries) do
    {
      "recovery_code_regenerated" => {},
      "recovery_code_acknowledged" => {},
      "recovery_code_invalid" => { attempted_action: "emergency_stop" },
      "account_updated" => { checkin_interval_days: { from: 30, to: 60 } },
      "trusted_contact_added" => { trusted_contact_id: 41 },
      "trusted_contact_changed" => {
        trusted_contact_id: 41,
        changed_fields: %w[email pause_duration_days],
        pause_duration_days: { from: 7, to: 10 }
      },
      "trusted_contact_removed" => { trusted_contact_id: 41 },
      "security_notice_sent" => { changes: %w[checkin_settings_changed trusted_contact_added] }
    }.each_with_index.map do |(action, metadata), index|
      AuditLog.log(action: action, user: user, metadata: metadata).tap do |log|
        log.update_column(:created_at, index.minutes.ago)
      end
    end
  end

  before { sign_in_as(user) }

  it "lists the new entries with readable actions and their details" do
    get audit_path

    expect(response).to have_http_status(:ok)
    rows = Nokogiri::HTML.parse(response.body).css("tbody tr").map { |row| row.css("td").map { |cell| cell.text.squish } }
    by_action = rows.to_h { |_time, action, details| [ action, details ] }

    expect(by_action).to include(
      "Recovery code regenerated" => "-",
      "Recovery code acknowledged" => "-",
      "Recovery code invalid" => '{"attempted_action" => "emergency_stop"}',
      "Account updated" => '{"checkin_interval_days" => {"from" => 30, "to" => 60}}',
      "Trusted contact added" => '{"trusted_contact_id" => 41}',
      "Trusted contact removed" => '{"trusted_contact_id" => 41}',
      "Security notice sent" => '{"changes" => ["checkin_settings_changed", "trusted_contact_added"]}'
    )
    expect(by_action["Trusted contact changed"]).to include(
      '"changed_fields" => ["email", "pause_duration_days"]',
      '"pause_duration_days" => {"from" => 7, "to" => 10}'
    )
  end

  it "exports the new entries to CSV" do
    get audit_path(format: :csv)

    expect(response).to have_http_status(:ok)
    rows = CSV.parse(response.body, headers: true).map(&:to_h)
    by_action = rows.to_h { |row| [ row["action"], row["metadata"] ] }

    expect(by_action).to include(
      "recovery_code_regenerated" => "",
      "recovery_code_invalid" => '{"attempted_action" => "emergency_stop"}',
      "account_updated" => '{"checkin_interval_days" => {"from" => 30, "to" => 60}}',
      "trusted_contact_added" => '{"trusted_contact_id" => 41}',
      "security_notice_sent" => '{"changes" => ["checkin_settings_changed", "trusted_contact_added"]}'
    )
  end
end
