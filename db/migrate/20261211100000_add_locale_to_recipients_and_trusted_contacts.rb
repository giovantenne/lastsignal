# frozen_string_literal: true

# The language a recipient or a trusted contact reads their emails and pages
# in, chosen by the owner. Everyone added before this reads English, as they
# always have.
class AddLocaleToRecipientsAndTrustedContacts < ActiveRecord::Migration[8.1]
  def change
    add_column :recipients, :locale, :string, null: false, default: "en"
    add_column :trusted_contacts, :locale, :string, null: false, default: "en"
  end
end
