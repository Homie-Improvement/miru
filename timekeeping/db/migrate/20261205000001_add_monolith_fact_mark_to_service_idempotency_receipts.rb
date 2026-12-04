# frozen_string_literal: true

# The monolith's fact mark a detach-entries command carries: a value from the
# monolith's timekeeping_fact_marks sequence, taken after the detach holds the
# agent's row lock. An entry write whose signed facts carry a lower mark was
# decided on facts read before that detach began, so it is refused.
#
# Every receipt stored before this column existed is set to 0, which never
# refuses: its detach finished before any facts that carry a mark were read.
# A receipt stored later with no mark comes from older code during a rollout,
# whose order against a write is unknown, so a null mark refuses.
class AddMonolithFactMarkToServiceIdempotencyReceipts < ActiveRecord::Migration[8.1]
  def up
    add_column :service_idempotency_receipts, :monolith_fact_mark, :bigint
    execute "UPDATE service_idempotency_receipts SET monolith_fact_mark = 0"
  end

  def down
    remove_column :service_idempotency_receipts, :monolith_fact_mark
  end
end
