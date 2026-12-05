# frozen_string_literal: true

# Key material and envelopes come from the browser as base64url without
# padding. The server cannot check what they contain, only that they decode
# to the size the format prescribes.
module Base64urlBytesValidation
  extend ActiveSupport::Concern

  BASE64URL_UNPADDED = /\A[A-Za-z0-9_-]+\z/

  private

  def validate_base64url_bytes(attribute, expected_bytes)
    value = self[attribute]
    return if value.blank?

    valid = value.match?(BASE64URL_UNPADDED) && base64url_decoded_bytesize(value) == expected_bytes
    errors.add(attribute, "must be #{expected_bytes} bytes, base64url encoded without padding") unless valid
  end

  def base64url_decoded_bytesize(value)
    Base64.urlsafe_decode64(value).bytesize
  rescue ArgumentError
    nil
  end
end
