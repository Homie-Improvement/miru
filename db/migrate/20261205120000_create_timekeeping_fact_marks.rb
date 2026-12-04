# frozen_string_literal: true

# A strictly increasing counter that orders an entry write's signed facts
# against an agent's detach (Timekeeping::ReferenceFacts.for_write). Only the
# id sequence is used; no row is ever inserted. A table rather than a bare
# sequence keeps the counter in db/schema.rb, which does not dump standalone
# sequences.
class CreateTimekeepingFactMarks < ActiveRecord::Migration[8.1]
  def change
    create_table :timekeeping_fact_marks # rubocop:disable Rails/CreateTableWithTimestamps
  end
end
