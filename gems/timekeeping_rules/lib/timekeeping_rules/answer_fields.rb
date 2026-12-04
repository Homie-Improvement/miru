# frozen_string_literal: true

module TimekeepingRules
  # The rule a replay-only entry update is matched by when its body holds
  # source values the monolith gateway read from the entry as it is now,
  # rather than values the retry supplied. The gateway names those fields in
  # the HEADER, and the body of the first attempt is rebuilt by taking only
  # them from the receipt's stored answer. Every other value stays as the
  # retry sent it, so a retry that changes one still rebuilds another body
  # and is refused.
  #
  # Pure: it reads its arguments and returns a new Hash, or nil.
  module AnswerFields
    # The request header the gateway names the fields in, comma-separated.
    HEADER = "Idempotency-Answer-Fields"
    # Only the entry's recorded origin is ever read from state the gateway
    # does not control. Any other name would let a retry skip the check on a
    # value it supplied.
    FIELDS = %w[source source_metadata].freeze
    SEPARATOR = ","

    module_function

    # The field names a header value lists, or nil when it is missing, empty
    # or names anything outside FIELDS, so the caller decides the refusal.
    def parse(value)
      names = value.to_s.split(SEPARATOR, -1).map(&:strip)
      return if names.empty? || names.any? { |name| !FIELDS.include?(name) }

      names.uniq
    end

    # body with each named field's value replaced by the answer's value. The
    # receipt fingerprint is a digest of the serialized body, key order
    # included, so a replaced key keeps its position (Hash#merge on an
    # existing key). nil when no field is named, or when the answer or the
    # body does not hold every named field, so an answer that cannot supply a
    # value gives a miss rather than a guessed match.
    def rebuilt_body(body, answer:, fields:)
      return if fields.empty? || !answer.is_a?(Hash) || !body.is_a?(Hash)
      return unless fields.all? { |field| answer.key?(field) && body.key?(field) }

      body.merge(answer.slice(*fields))
    end
  end
end
