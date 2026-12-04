# frozen_string_literal: true

class TimesheetEntry < ApplicationRecord
  include Discardable
  include Searchable
  audited associated_with: :company,
    only: [:duration, :work_date, :note, :bill_status, :review_status, :project_id, :user_id, :agent_id, :source, :source_metadata, :proof_url, :proof_metadata, :discarded_at]
  attribute :agent_id, :integer
  attribute :proof_url, :string
  attribute :source, :string, default: "manual"
  attribute :source_metadata, :json, default: {}
  attribute :proof_metadata, :json, default: {}
  attribute :review_status, :integer
  enum :bill_status, [:non_billable, :unbilled, :billed], validate: true
  enum :review_status, [:not_required, :pending_review, :approved, :rejected], validate: true

  SOURCES = %w[manual cli mcp automation import].freeze
  SOURCE_METADATA_KEYS = %w[tool skill mcp_server].freeze
  SOURCE_METADATA_MAX_LENGTH = 100
  PROOF_METADATA_MAX_KEYS = 20
  PROOF_METADATA_MAX_LENGTH = 200
  # A6: what an employee's edit of a locked entry is refused with, by this
  # model's validation and, after cutover, by the gateway for Timekeeping's
  # and the prepared store's entry_locked refusal.
  LOCKED_EDIT_MESSAGE = "Cannot edit a locked timesheet entry. Please contact admin."
  SOURCE_LABELS = {
    "manual" => "Manual",
    "cli" => "CLI",
    "mcp" => "MCP",
    "automation" => "Automation",
    "import" => "Import"
  }.freeze

  belongs_to :user
  belongs_to :project
  belongs_to :agent, optional: true

  pg_search_scope :pg_search,
    against: [:note],
    using: {
      tsearch: {
        prefix: true,
        dictionary: "english"
      }
    }

  has_one :invoice_line_item, dependent: :destroy
  has_one :client, through: :project
  has_one :company, through: :client

  before_validation :ensure_bill_status_is_set
  before_validation :ensure_review_status_is_set
  before_validation :ensure_bill_status_is_not_billed, on: :create
  before_validation :ensure_billed_status_should_not_be_changed, on: :update
  before_validation :normalize_source_fields
  before_validation :normalize_proof_metadata
  before_save :assign_company_from_project, if: -> { company_id.nil? || will_save_change_to_project_id? }
  after_create { notify_created }

  validates :duration, :work_date, :bill_status, :review_status, presence: true
  validates :duration, numericality: {
    less_than_or_equal_to: TimekeepingRules::EntryRules::MAX_DURATION, greater_than_or_equal_to: 0.0
  }
  validates :source, inclusion: { in: SOURCES }
  validates :proof_url, length: { maximum: 2000 }, allow_blank: true
  validate :validate_agent_exists, if: -> { !agent_id.nil? && will_save_change_to_agent_id? }
  validate :validate_billable_project
  validate :validate_agent_belongs_to_workspace
  validate :prevent_edit_if_locked, on: :update

  scope :in_workspace, -> (company) { where(project_id: company&.project_ids) }
  scope :during, -> (from, to) { where(work_date: from..to).order(work_date: :desc) }

  delegate :name, to: :project, prefix: true, allow_nil: true
  delegate :name, to: :client, prefix: true, allow_nil: true
  delegate :full_name, to: :user, prefix: true, allow_nil: true

  # Alias for backward compatibility
  def user_name
    user_full_name
  end

  scope :search_import, -> { includes(:project, :client, :user) }


  # The source and source_metadata a save stores for the given values: the
  # metadata sliced to SOURCE_METADATA_KEYS with blank values dropped, and the
  # source inferred from it. A write forwarded to another store sends these,
  # so it records the same origin a save would.
  def self.normalized_source_fields(source:, source_metadata:)
    metadata = normalized_source_metadata(source_metadata)
    { "source" => inferred_source(source, metadata), "source_metadata" => metadata }
  end

  def self.normalized_source_metadata(source_metadata)
    return {} unless source_metadata.is_a?(Hash)

    source_metadata.deep_stringify_keys
      .slice(*SOURCE_METADATA_KEYS)
      .transform_values { |value| value.to_s.strip.presence&.slice(0, SOURCE_METADATA_MAX_LENGTH) }
      .compact_blank
  end

  def self.inferred_source(source, metadata)
    return "import" if source.to_s.downcase == "import"
    return "mcp" if metadata["mcp_server"].present?
    return "automation" if metadata["tool"].present?

    normalized_source = (source.to_s.presence || "manual").downcase
    SOURCES.include?(normalized_source) ? normalized_source : "manual"
  end
  private_class_method :normalized_source_metadata, :inferred_source

  def snippet
    {
      id:,
      project: project.name,
      project_id:,
      client: project.client.name,
      duration:,
      note:,
      work_date:,
      bill_status:,
      review_status:,
      team_member: user.full_name,
      agent_id:,
      agent_name: agent&.name,
      source:,
      source_label:,
      source_metadata:,
      proof_url:,
      proof_metadata:,
      type: "timesheet"
    }
  end

  def source_label
    return nil if source == "manual" && source_tool.blank?

    parts = []
    parts << source_tool_label if source_tool.present?
    parts << "via #{SOURCE_LABELS.fetch(source)}" if source != "manual"
    parts << SOURCE_LABELS.fetch(source) if parts.empty?
    parts.join(" ")
  end

  def source_tool
    source_metadata["tool"].presence
  end

  def source_tool_label
    source_tool.to_s.split(/[_-]/).reject(&:blank?).map(&:capitalize).join(" ")
  end

  def formatted_duration
    total_minutes = duration.to_i
    hours = total_minutes / 60
    minutes = total_minutes % 60
    format("%02d:%02d", hours, minutes)
  end

  def formatted_work_date
    CompanyDateFormattingService.new(work_date, company:).process
  end

  # The one place TimesheetEntries::Created is raised. A save in the legacy
  # store calls it from after_create with the ambient user; a create another
  # store owns calls it on the record built from that store's answer, with
  # the actor of the write that made it.
  def notify_created(actor: Current.user)
    Rails.event.notify(TimesheetEntries::Created.new(self, actor:))
    nil
  end

  private

    # Keeps the stored company_id equal to project -> client -> company, the
    # tenant the Timekeeping handoff copies entries under. Reads of the entry's
    # company still go through the has_one :company association.
    # No database key checks agent_id, so a supplied id must name an agent row
    # that still exists; a cached agent object is not enough. The shared lock
    # holds that row until this save commits, so Agent#destroy, which locks it
    # first, cannot delete it in between.
    def validate_agent_exists
      return if Agent.where(id: agent_id).lock("FOR SHARE").exists?

      errors.add(:agent, :required)
    end

    def assign_company_from_project
      self.company_id = project.client.company_id
    end

    def ensure_bill_status_is_set
      return if bill_status.present? || project.nil?

      if project.billable
        self.bill_status = :unbilled
      else
        self.bill_status = :non_billable
      end
    end

    def ensure_review_status_is_set
      if agent.present?
        self.review_status = :pending_review if review_status.blank? || review_status == "not_required"
        return
      end

      return if review_status.present?

      self.review_status = :not_required
    end

    def ensure_bill_status_is_not_billed
      errors.add(:timesheet_entry, I18n.t(:errors)[:create_billed_entry]) if billed?
    end

    def ensure_billed_status_should_not_be_changed
      return if Current.user.nil?

      errors.add(:timesheet_entry, I18n.t(:errors)[:bill_status_billed]) if
      self.bill_status_changed? && self.bill_status_was == "billed" && Current.user.primary_role(Current.company) == "employee"
    end

    def validate_billable_project
      if !project&.billable && bill_status == "unbilled"
        errors.add(:base, I18n.t("errors.validate_billable_project"))
      end
    end

    def validate_agent_belongs_to_workspace
      return if agent.blank?

      if company.blank? || agent.company_id != company.id
        errors.add(:agent, "must belong to the same company")
      end

      errors.add(:user, "must match the agent user") if user_id.present? && agent.user_id != user_id
    end

    def prevent_edit_if_locked
      return if Current.user.nil?

      if locked && Current.user.primary_role(Current.company) == "employee"
        errors.add(:base, LOCKED_EDIT_MESSAGE)
      end
    end

    def normalize_source_fields
      fields = self.class.normalized_source_fields(source:, source_metadata:)
      self.source_metadata = fields["source_metadata"]
      self.source = fields["source"]
    end

    def normalize_proof_metadata
      self.proof_metadata = normalized_proof_metadata
    end

    def normalized_proof_metadata
      return {} unless proof_metadata.is_a?(Hash)

      proof_metadata.deep_stringify_keys.each_with_object({}).with_index do |((key, value), acc), index|
        break acc if index >= PROOF_METADATA_MAX_KEYS

        normalized_value = normalized_proof_metadata_value(value)
        next if normalized_value.blank? && normalized_value != false && normalized_value != 0

        acc[key.to_s.slice(0, SOURCE_METADATA_MAX_LENGTH)] = normalized_value
      end
    end

    def normalized_proof_metadata_value(value)
      case value
      when Numeric, TrueClass, FalseClass
        value
      else
        value.to_s.strip.presence&.slice(0, PROOF_METADATA_MAX_LENGTH)
      end
    end
end
