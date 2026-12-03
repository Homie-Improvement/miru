# frozen_string_literal: true

require "digest"
require "json"

module TimekeepingRules
  # The one rule both entry owners use to fingerprint an idempotency receipt,
  # so a receipt one owner stored and a handoff carried to the other still
  # matches a retry of the same request.
  #
  # Pure: it hashes the values as JSON.generate serializes them. Key order is
  # part of that serialization and is kept, never sorted, because receipts
  # already stored hold digests of exactly these bytes.
  module RequestFingerprint
    # The request header a caller names the fingerprint of its request values in.
    HEADER = "Idempotency-Fingerprint"
    # A digest as digest returns it: 64 lowercase hexadecimal characters.
    FORMAT = /\A[0-9a-f]{64}\z/

    module_function

    def digest(values)
      Digest::SHA256.hexdigest(JSON.generate(values))
    end
  end
end
