# frozen_string_literal: true

require "rails_helper"

RSpec.describe Timekeeping::ReservationClient do
  it "two companies' prepares each carry their own path and a fresh one-operation service token, never the shared TIMEKEEPING_SERVICE_TOKEN" do
    with_timekeeping_env(Timekeeping::EntryApiClient::BASE_URL_ENV => "http://timekeeping.test",
                         Timekeeping::UserToken::PRIVATE_KEY_ENV => timekeeping_key_pair.to_pem) do
      with_timekeeping_service_token do |shared_token|
        fake = TimekeepingContract::FakeTimekeeping.new(token_public_key: timekeeping_key_pair.public_key)
        generation = TimekeepingOwnership.current.generation
        fake.generation = generation
        # Real company rows, so the ids the client sends are the monolith's own.
        companies = Array.new(2) do
          company_id = create(:company).id
          user_id = fake.add_user(company_id:, role: "admin")
          project_id = fake.add_project(company_id:)
          entry = fake.add_entry(company_id:, user_id:, project_id:)
          # A second invoice of the same company needs its own entry: the first
          # invoice's prepare holds this one provisionally.
          later_entry = fake.add_entry(company_id:, user_id:, project_id:)
          { company_id:, entry_id: entry["id"], later_entry_id: later_entry["id"] }
        end
        request_for = lambda do |company, invoice_id, entry_key = :entry_id|
          Invoices::ReservationRequest.new(
            company_id: company[:company_id], invoice_id:, operation_id: SecureRandom.uuid,
            generation:, disposition: "active", entries: [company[entry_key]]
          )
        end
        # One client instance serves both companies, so nothing it remembers may cross between them.
        client = described_class.new(http: TimekeepingContract::FakeClient.new(timekeeping: fake, relay: nil))
        first_request = request_for.call(companies[0], 501)

        outcomes = [
          client.prepare(first_request),
          client.prepare(request_for.call(companies[1], 502)),
          client.prepare(request_for.call(companies[0], 503, :later_entry_id))
        ]
        expect(outcomes.map(&:state)).to eq(%w[prepared prepared prepared])

        sent = fake.requests
        expect(sent.size).to eq(3)
        expected_companies = [companies[0], companies[1], companies[0]].pluck(:company_id)
        sent.zip(expected_companies).each do |request, company_id|
          # "Build the path from the request's stored company_id."
          expect(request[:path]).to eq("/v1/companies/#{company_id}/reservations/prepare")
          token = TimekeepingContract::Wire.bearer(request[:headers])
          # "The client never sends the shared `TIMEKEEPING_SERVICE_TOKEN` and never caches a token."
          expect(token).not_to eq(shared_token)
          # "The default mints a new `Timekeeping::ServiceToken` on each call, for the request's company and the one operation."
          claims = Timekeeping::ServiceToken.verify(token, public_key: timekeeping_key_pair.public_key)
          expect(claims.company_id).to eq(company_id)
          expect(claims.operations).to eq(["reservations.prepare"])
        end

        tokens = sent.map { |request| TimekeepingContract::Wire.bearer(request[:headers]) }
        expect(tokens.uniq.size).to eq(3)
        expect(fake.reservations_for(companies[0][:entry_id]).pluck("invoice_id")).to eq([501])
        expect(fake.reservations_for(companies[1][:entry_id]).pluck("invoice_id")).to eq([502])
        expect(fake.reservations_for(companies[0][:later_entry_id]).pluck("invoice_id")).to eq([503])

        # Sending the same request again mints a new token rather than reusing the first.
        client.prepare(first_request)
        repeat = fake.requests.last
        expect(repeat[:path]).to eq("/v1/companies/#{companies[0][:company_id]}/reservations/prepare")
        repeat_token = TimekeepingContract::Wire.bearer(repeat[:headers])
        expect(repeat_token).not_to eq(tokens.first)
        expect(repeat_token).not_to eq(shared_token)
      end
    end
  end

  context "more tests 10" do
    it "a prepare 200 that lists a requested entry under another company is refused as not_found, never prepared" do
      answer = Struct.new(:status, :body)
      request = Invoices::ReservationRequest.new(
        company_id: 41, invoice_id: 501, operation_id: SecureRandom.uuid,
        generation: 2, disposition: "active", entries: [7001, 7002]
      )
      http = lambda do |_method, _path, headers:, body:|
        answer.new(200, {
          "operation_id" => body["operation_id"], "state" => "prepared",
          "entries" => [{ "entry_id" => 7001, "company_id" => 41 }, { "entry_id" => 7002, "company_id" => 42 }]
        })
      end
      client = described_class.new(http:, credential: ->(**) { "token" })

      outcome = client.prepare(request)

      # "While Timekeeping owns the data, the invoice line-item company check uses each entry's company from the prepare response, as rule L8 says, and still refuses another company's entry with nothing changed"
      expect(outcome.state).to eq("refused")
      expect(outcome.conflicts).to include({ entry_id: 7002, reason: "not_found" })
      expect(outcome.conflicts.pluck(:entry_id)).not_to include(7001)
    end
  end

  context "more tests 11" do
    it "a prepare 200 that leaves out a requested entry or carries no entries list never answers prepared" do
      answer = Struct.new(:status, :body)
      request = Invoices::ReservationRequest.new(
        company_id: 41, invoice_id: 501, operation_id: SecureRandom.uuid,
        generation: 2, disposition: "active", entries: [7001, 7002]
      )
      bodies = [
        { "state" => "prepared", "entries" => [{ "entry_id" => 7001, "company_id" => 41 }] },
        { "state" => "prepared" },
        { "state" => "prepared", "entries" => [{ "entry_id" => "7001", "company_id" => 41 },
                                               { "entry_id" => 7002, "company_id" => 41 }] },
        { "state" => "prepared", "entries" => [{ "entry_id" => 7001, "company_id" => 41 },
                                               { "entry_id" => 7002, "company_id" => nil }] }
      ]

      states = bodies.map do |prepared_body|
        http = lambda do |_method, _path, headers:, body:|
          answer.new(200, prepared_body.merge("operation_id" => body["operation_id"]))
        end
        described_class.new(http:, credential: ->(**) { "token" }).prepare(request).state
      end

      # An answer that does not confirm every requested entry under the request's company must fail closed.
      expect(states).to all(satisfy { |state| %w[refused retryable].include?(state) })
    end
  end

  context "more tests 12" do
    it "a prepare 200 that lists a requested entry under another company answers refused with a not_found conflict for that entry" do
      answer = Struct.new(:status, :body)
      invoice_company_id = 7
      other_company_id = 8
      own_entry_id = 11
      foreign_entry_id = 12
      sent_paths = []
      http = lambda do |_method, path, headers:, body:|
        sent_paths << path
        answer.new(200, {
          "operation_id" => body.fetch("operation_id"),
          "state" => "prepared",
          "entries" => [
            { "entry_id" => own_entry_id, "company_id" => invoice_company_id },
            { "entry_id" => foreign_entry_id, "company_id" => other_company_id }
          ]
        })
      end
      request = Invoices::ReservationRequest.new(
        company_id: invoice_company_id, invoice_id: 501, operation_id: SecureRandom.uuid,
        generation: 1, disposition: "active", entries: [own_entry_id, foreign_entry_id]
      )

      outcome = described_class.new(http:, credential: ->(**) { "token" }).prepare(request)

      # "While Timekeeping owns the data, the invoice line-item company check uses each entry's company from the prepare response, as rule L8 says, and still refuses another company's entry with nothing changed"
      expect(outcome.state).to eq("refused")
      expect(outcome.conflicts).to include({ entry_id: foreign_entry_id, reason: "not_found" })
      expect(outcome.conflicts.pluck(:entry_id)).not_to include(own_entry_id)
      # The request is only ever sent under the invoice's own company.
      expect(sent_paths).to all(start_with("/v1/companies/#{invoice_company_id}/"))
    end

    it "a prepare 200 that leaves a requested entry out of its entries answers refused, never prepared" do
      answer = Struct.new(:status, :body)
      http = lambda do |_method, _path, headers:, body:|
        answer.new(200, {
          "operation_id" => body.fetch("operation_id"),
          "state" => "prepared",
          "entries" => [{ "entry_id" => 21, "company_id" => 7 }]
        })
      end
      request = Invoices::ReservationRequest.new(
        company_id: 7, invoice_id: 502, operation_id: SecureRandom.uuid,
        generation: 1, disposition: "active", entries: [21, 22]
      )

      outcome = described_class.new(http:, credential: ->(**) { "token" }).prepare(request)

      # "While Timekeeping owns the data, the invoice line-item company check uses each entry's company from the prepare response, as rule L8 says, and still refuses another company's entry with nothing changed"
      expect(outcome.state).to eq("refused")
      expect(outcome.conflicts).to include({ entry_id: 22, reason: "not_found" })
    end
  end

  context "more tests 13" do
    it "a prepare 200 that lists a requested entry under another company answers refused with a not_found conflict for that entry" do
      answer = Struct.new(:status, :body).new(
        200,
        { "operation_id" => "op", "state" => "prepared",
          "entries" => [{ "entry_id" => 11, "company_id" => 7 }, { "entry_id" => 12, "company_id" => 8 }] }
      )
      http = ->(_method, _path, headers:, body:) { answer }
      request = Invoices::ReservationRequest.new(
        company_id: 7, invoice_id: 501, operation_id: SecureRandom.uuid,
        generation: 2, disposition: "active", entries: [11, 12]
      )

      outcome = described_class.new(http:, credential: ->(**) { "token" }).prepare(request)

      # "While Timekeeping owns the data, the invoice line-item company check uses each entry's company from the prepare response, as rule L8 says, and still refuses another company's entry with nothing changed"
      expect(outcome.state).to eq("refused")
      expect(outcome.conflicts).to eq([{ entry_id: 12, reason: "not_found" }])
    end
  end

  context "more tests 14" do
    it "a prepare 200 that leaves out a requested entry answers refused, never prepared" do
      answer = Struct.new(:status, :body).new(
        200, { "operation_id" => "op", "state" => "prepared", "entries" => [{ "entry_id" => 11, "company_id" => 7 }] }
      )
      http = ->(_method, _path, headers:, body:) { answer }
      request = Invoices::ReservationRequest.new(
        company_id: 7, invoice_id: 501, operation_id: SecureRandom.uuid,
        generation: 2, disposition: "active", entries: [11, 12]
      )

      outcome = described_class.new(http:, credential: ->(**) { "token" }).prepare(request)

      expect(outcome.state).to eq("refused")
      expect(outcome.conflicts).to eq([{ entry_id: 12, reason: "not_found" }])
    end
  end

  context "more tests 15" do
    it "a prepare 200 with no entries list answers retryable, so a missing company never counts as a pass" do
      answer = Struct.new(:status, :body).new(200, { "operation_id" => "op", "state" => "prepared" })
      http = ->(_method, _path, headers:, body:) { answer }
      request = Invoices::ReservationRequest.new(
        company_id: 7, invoice_id: 501, operation_id: SecureRandom.uuid,
        generation: 2, disposition: "active", entries: [11]
      )

      outcome = described_class.new(http:, credential: ->(**) { "token" }).prepare(request)

      expect(outcome.state).to eq("retryable")
    end
  end

  context "more tests 16" do
    it "a prepare 200 listing every requested entry under the request's company answers prepared and keeps each entry's company" do
      answer = Struct.new(:status, :body).new(
        200,
        { "operation_id" => "op", "state" => "prepared",
          "entries" => [{ "entry_id" => 11, "company_id" => 7 }, { "entry_id" => 12, "company_id" => 7 }] }
      )
      http = ->(_method, _path, headers:, body:) { answer }
      request = Invoices::ReservationRequest.new(
        company_id: 7, invoice_id: 501, operation_id: SecureRandom.uuid,
        generation: 2, disposition: "active", entries: [11, 12]
      )

      outcome = described_class.new(http:, credential: ->(**) { "token" }).prepare(request)

      expect(outcome.state).to eq("prepared")
      expect(outcome.entries).to eq([{ entry_id: 11, company_id: 7 }, { entry_id: 12, company_id: 7 }])
      expect(outcome.entries).to be_frozen
      expect(Invoices::ReservationOutcome.new(state: "prepared", conflicts: [], counts: {}).entries).to eq([])
    end
  end

  context "more tests 17" do
    it "prepare answering 200 that lists a requested entry under another company is refused as not_found, never prepared" do
      answer = Struct.new(:status, :body)
      request = Invoices::ReservationRequest.new(
        company_id: 41, invoice_id: 501, operation_id: SecureRandom.uuid,
        generation: 2, disposition: "active", entries: [7001, 7002]
      )
      http = lambda do |_method, _path, headers:, body:|
        answer.new(200, {
          "operation_id" => body["operation_id"], "state" => "prepared",
          "entries" => [{ "entry_id" => 7001, "company_id" => 41 }, { "entry_id" => 7002, "company_id" => 99 }]
        })
      end
      client = described_class.new(http:, credential: ->(**) { "token" })

      outcome = client.prepare(request)

      # "While Timekeeping owns the data, the invoice line-item company check uses each entry's company from the prepare response, as rule L8 says, and still refuses another company's entry with nothing changed"
      expect(outcome.state).to eq("refused")
      expect(outcome.conflicts).to include({ entry_id: 7002, reason: "not_found" })
      expect(outcome.conflicts.pluck(:entry_id)).not_to include(7001)
    end
  end

  context "more tests 18" do
    it "prepare answering 200 that leaves out a requested entry is refused as not_found for that entry" do
      answer = Struct.new(:status, :body)
      request = Invoices::ReservationRequest.new(
        company_id: 41, invoice_id: 502, operation_id: SecureRandom.uuid,
        generation: 2, disposition: "active", entries: [7101, 7102]
      )
      http = lambda do |_method, _path, headers:, body:|
        answer.new(200, {
          "operation_id" => body["operation_id"], "state" => "prepared",
          "entries" => [{ "entry_id" => 7101, "company_id" => 41 }]
        })
      end
      client = described_class.new(http:, credential: ->(**) { "token" })

      outcome = client.prepare(request)

      # An entry the answer does not confirm has no known company, so the save must not settle with it.
      expect(outcome.state).to eq("refused")
      expect(outcome.conflicts).to include({ entry_id: 7102, reason: "not_found" })
    end
  end

  context "more tests 19" do
    it "prepare answering 200 with no entries field or a malformed entry is never treated as prepared" do
      answer = Struct.new(:status, :body)
      request = Invoices::ReservationRequest.new(
        company_id: 41, invoice_id: 503, operation_id: SecureRandom.uuid,
        generation: 2, disposition: "active", entries: [7201]
      )
      bodies = [
        { "state" => "prepared" },
        { "state" => "prepared", "entries" => [{ "entry_id" => "7201", "company_id" => 41 }] },
        { "state" => "prepared", "entries" => "7201" }
      ]

      states = bodies.map do |answer_body|
        http = ->(_method, _path, headers:, body:) { answer.new(200, answer_body.merge("operation_id" => body["operation_id"])) }
        described_class.new(http:, credential: ->(**) { "token" }).prepare(request).state
      end

      # A body that breaks the contract's response_entry_fields carries no company to check, so it must fail closed.
      expect(states).to all(eq("retryable"))
    end
  end

  context "more tests 2" do
    it "a draft prepare for an entry only a kept sent invoice's line claims is refused on_another_invoice, and its abort leaves nothing reserved for any requested entry" do
      with_timekeeping_env(Timekeeping::UserToken::PRIVATE_KEY_ENV => timekeeping_key_pair.to_pem) do
        company = create(:company)
        invoice_client = create(:client, company:)
        user = create(:user, current_workspace_id: company.id)
        project = create(:project, client: invoice_client, billable: true)
        claimed = create(:timesheet_entry, user:, project:, bill_status: "unbilled")
        unclaimed = create(:timesheet_entry, user:, project:, bill_status: "unbilled")
        fake = TimekeepingContract::FakeTimekeeping.new(token_public_key: timekeeping_key_pair.public_key)
        fake.generation = TimekeepingOwnership.current.generation
        fake_user_id = fake.add_user(company_id: company.id, role: "admin")
        fake_project_id = fake.add_project(company_id: company.id)
        [claimed, unclaimed].each do |entry|
          fake.add_entry(company_id: company.id, user_id: fake_user_id, project_id: fake_project_id, id: entry.id)
        end
        sent = create(:invoice, company:, client: invoice_client, status: :sent)
        create(:invoice_line_item, invoice: sent, timesheet_entry_id: claimed.id, rate: 100, quantity: 60)
        draft = create(:invoice, company:, client: invoice_client)
        request = Invoices::ReservationRequest.new(
          company_id: company.id, invoice_id: draft.id, operation_id: SecureRandom.uuid,
          generation: fake.generation, disposition: "active",
          entries: Invoices::ReservationRequest.canonical_entries([claimed.id, unclaimed.id])
        )
        client = described_class.new(http: TimekeepingContract::FakeClient.new(timekeeping: fake, relay: nil))

        # "In the timekeeping owner state, a draft prepare for an entry claimed only by a kept (sent after cutover) invoice's lines or holdings is refused, and the KTD9 example passes in the timekeeping state."
        outcome = client.prepare(request)
        expect(outcome.state).to eq("refused")
        expect(outcome.conflicts).to eq([{ entry_id: claimed.id, reason: "on_another_invoice" }])

        # The refusal must end in a terminal abort that drops whatever the service held for the draft,
        # including the entry nobody else claims, and a second delivery of that abort changes nothing.
        expect(client.abort(request).state).to eq("aborted")
        expect(client.abort(request).state).to eq("aborted")
        expect(fake.reservations_for(claimed.id)).to eq([])
        expect(fake.reservations_for(unclaimed.id)).to eq([])
        expect(fake.entry_locked?(unclaimed.id)).to be(false)
      end
    end
  end

  context "more tests 3" do
    it "a retried draft prepare refused for a kept sent invoice's holding-only claim is refused again and a repeated abort leaves nothing reserved" do
      with_timekeeping_env(Timekeeping::UserToken::PRIVATE_KEY_ENV => timekeeping_key_pair.to_pem) do
        company = create(:company)
        invoice_client = create(:client, company:)
        user = create(:user, current_workspace_id: company.id)
        project = create(:project, client: invoice_client, billable: true)
        entry = create(:timesheet_entry, user:, project:, bill_status: "unbilled")
        fake = TimekeepingContract::FakeTimekeeping.new(token_public_key: timekeeping_key_pair.public_key)
        fake.generation = TimekeepingOwnership.current.generation
        fake_user_id = fake.add_user(company_id: company.id, role: "admin")
        fake_project_id = fake.add_project(company_id: company.id)
        fake.add_entry(company_id: company.id, user_id: fake_user_id, project_id: fake_project_id, id: entry.id)
        sent = create(:invoice, company:, client: invoice_client, status: :sent)
        InvoiceEntryHolding.create!(
          company_id: company.id, invoice_id: sent.id, entry_ids: [entry.id], disposition: "active"
        )
        draft = create(:invoice, company:, client: invoice_client)
        request = Invoices::ReservationRequest.new(
          company_id: company.id, invoice_id: draft.id, operation_id: SecureRandom.uuid,
          generation: fake.generation, disposition: "active", entries: [entry.id]
        )
        client = described_class.new(http: TimekeepingContract::FakeClient.new(timekeeping: fake, relay: nil))
        expected_conflicts = [{ entry_id: entry.id, reason: "on_another_invoice" }]

        # "In the timekeeping owner state, a draft prepare for an entry claimed only by a kept (sent after cutover) invoice's lines or holdings is refused, and the KTD9 example passes in the timekeeping state."
        first = client.prepare(request)
        expect(first.state).to eq("refused")
        expect(first.conflicts).to eq(expected_conflicts)
        expect(client.abort(request).state).to eq("aborted")

        # A retry of the same operation while the other invoice's claim stands gets the same refusal,
        # and repeating the abort adds no reservation and stays terminal.
        retried = client.prepare(request)
        expect(retried.state).to eq("refused")
        expect(retried.conflicts).to eq(expected_conflicts)
        expect(client.abort(request).state).to eq("aborted")
        expect(fake.reservations_for(entry.id)).to eq([])
        expect(InvoiceEntryHolding.where(company_id: company.id, invoice_id: draft.id)).to be_empty
      end
    end
  end

  context "more tests 4" do
    it "a draft prepare for an entry only a kept sent invoice's grouped line claims is refused on_another_invoice while the draft's own holding does not refuse" do
      with_timekeeping_env(Timekeeping::UserToken::PRIVATE_KEY_ENV => timekeeping_key_pair.to_pem) do
        company = create(:company)
        invoice_client = create(:client, company:)
        user = create(:user, current_workspace_id: company.id)
        project = create(:project, client: invoice_client, billable: true)
        grouped = create(:timesheet_entry, user:, project:, bill_status: "unbilled")
        own = create(:timesheet_entry, user:, project:, bill_status: "unbilled")
        fake = TimekeepingContract::FakeTimekeeping.new(token_public_key: timekeeping_key_pair.public_key)
        fake.generation = TimekeepingOwnership.current.generation
        fake_user_id = fake.add_user(company_id: company.id, role: "admin")
        fake_project_id = fake.add_project(company_id: company.id)
        [grouped, own].each do |entry|
          fake.add_entry(company_id: company.id, user_id: fake_user_id, project_id: fake_project_id, id: entry.id)
        end
        sent = create(:invoice, company:, client: invoice_client, status: :sent)
        aggregate = create(:invoice_line_item, invoice: sent, timesheet_entry: nil, rate: 100, quantity: 60)
        create(:invoice_line_item_time_entry, invoice_line_item: aggregate, timesheet_entry_id: grouped.id)
        InvoiceEntryHolding.where(company_id: company.id, invoice_id: sent.id).delete_all
        draft = create(:invoice, company:, client: invoice_client)
        InvoiceEntryHolding.where(company_id: company.id, invoice_id: draft.id).delete_all
        InvoiceEntryHolding.create!(
          company_id: company.id, invoice_id: draft.id, entry_ids: [own.id], disposition: "active"
        )
        client = described_class.new(http: TimekeepingContract::FakeClient.new(timekeeping: fake, relay: nil))
        build_request = lambda do |entries|
          Invoices::ReservationRequest.new(
            company_id: company.id, invoice_id: draft.id, operation_id: SecureRandom.uuid,
            generation: fake.generation, disposition: "active", entries:
          )
        end

        # The draft's own holding is not another invoice's claim, so its re-prepare is accepted.
        expect(client.prepare(build_request.call([own.id])).state).to eq("prepared")

        # "In the timekeeping owner state, a draft prepare for an entry claimed only by a kept (sent after cutover) invoice's lines or holdings is refused, and the KTD9 example passes in the timekeeping state."
        refused = client.prepare(build_request.call([grouped.id]))
        expect(refused.state).to eq("refused")
        expect(refused.conflicts).to eq([{ entry_id: grouped.id, reason: "on_another_invoice" }])
      end
    end
  end

  context "more tests 5" do
    # "In the timekeeping owner state, a draft prepare for an entry claimed only by a kept (sent after cutover) invoice's lines or holdings is refused, and the KTD9 example passes in the timekeeping state."
    it "prepare refuses on_another_invoice an entry that only a kept sent invoice's direct line claims, though the service answers prepared" do
      company = create(:company)
      client_row = create(:client, company:)
      project = create(:project, client: client_row, billable: true)
      user = create(:user, current_workspace_id: company.id)
      create(:employment, company:, user:)
      entry = create(:timesheet_entry, user:, project:, bill_status: "unbilled")
      sent = create(:invoice, company:, client: client_row, status: :sent)
      create(:invoice_line_item, invoice: sent, timesheet_entry_id: entry.id, rate: 100, quantity: 60)
      InvoiceEntryHolding.where(company_id: company.id, invoice_id: sent.id).delete_all
      draft = create(:invoice, company:, client: client_row)

      answer = Struct.new(:status, :body)
      http = lambda do |_method, _path, headers:, body:|
        answer.new(200, { "state" => "prepared",
                          "entries" => [{ described_class::ENTRY_ID_FIELD => entry.id,
                                          described_class::ENTRY_COMPANY_FIELD => company.id }] })
      end
      request = Invoices::ReservationRequest.new(
        company_id: company.id, invoice_id: draft.id, operation_id: SecureRandom.uuid,
        generation: 2, disposition: "active", entries: [entry.id]
      )

      outcome = described_class.new(http:, credential: ->(**) { "token" }).prepare(request)

      expect(outcome.state).to eq("refused")
      expect(outcome.conflicts).to eq([{ entry_id: entry.id, reason: "on_another_invoice" }])
    end
  end

  context "service answers other than prepared beside a local claim" do
    def tk_claim_answer_request
      company = create(:company)
      client_row = create(:client, company:)
      project = create(:project, client: client_row, billable: true)
      user = create(:user, current_workspace_id: company.id)
      entry = create(:timesheet_entry, user:, project:, bill_status: "unbilled")
      sent = create(:invoice, company:, client: client_row, status: :sent)
      create(:invoice_line_item, invoice: sent, timesheet_entry_id: entry.id, rate: 100, quantity: 60)
      InvoiceEntryHolding.where(company_id: company.id, invoice_id: sent.id).delete_all
      draft = create(:invoice, company:, client: client_row)
      Invoices::ReservationRequest.new(
        company_id: company.id, invoice_id: draft.id, operation_id: SecureRandom.uuid,
        generation: 2, disposition: "active", entries: [entry.id]
      )
    end

    def tk_claim_answer_client(status, body)
      answer = Struct.new(:status, :body)
      described_class.new(http: ->(*, **) { answer.new(status, body) }, credential: ->(**) { "token" })
    end

    it "a retryable unresolved_operation answer becomes an on_another_invoice refusal, because no retry clears another invoice's claim" do
      request = tk_claim_answer_request
      error = described_class::ERRORS.fetch("unresolved_operation")
      reason = error["reason"] || error.dig("body", "reason")

      outcome = tk_claim_answer_client(error.fetch("status"), { "reason" => reason }).prepare(request)

      expect(outcome.state).to eq("refused")
      expect(outcome.conflicts).to eq([{ entry_id: request.entries.first, reason: "on_another_invoice" }])
    end

    it "a retryable answer stays retryable without waiting when another transaction holds the entry's claim lock" do
      request = tk_claim_answer_request
      error = described_class::ERRORS.fetch("unresolved_operation")
      reason = error["reason"] || error.dig("body", "reason")
      key = Invoices::OtherInvoiceClaimCheck.lock_key(request.company_id, request.entries.first)
      lock_sql = ->(function) { ApplicationRecord.sanitize_sql_array(["SELECT #{function}(hashtextextended(?, 0))", key]) }

      # A second connection stands for another save that took this entry's
      # lock earlier in its transaction and now waits on a lock this save
      # holds. Waiting here would close that cycle; lock_timeout turns such a
      # wait into an error instead of a hung example.
      outcome = InvoiceOperationsRecord.with_connection do |other_connection|
        other_connection.select_value(lock_sql.call("pg_advisory_lock"))
        ApplicationRecord.transaction do
          ApplicationRecord.connection.execute("SET LOCAL lock_timeout = '2s'")
          tk_claim_answer_client(error.fetch("status"), { "reason" => reason }).prepare(request)
        end
      ensure
        other_connection.select_value(lock_sql.call("pg_advisory_unlock"))
      end

      expect(outcome.state).to eq("retryable")
      expect(outcome.conflicts).to eq([])
    end

    it "names a busy claim lock with a reason the contract does not define as one of its errors" do
      contract_reasons = described_class::ERRORS.values.map { |error| error["reason"] || error.dig("body", "reason") }

      expect(contract_reasons).not_to include(described_class::CLAIM_LOCK_BUSY_REASON)
    end

    it "a conflict refusal from the service passes through with its own conflicts" do
      request = tk_claim_answer_request
      body = { "reason" => described_class::CONFLICT_REASON,
               "conflicts" => [{ "entry_id" => request.entries.first, "reason" => "provisional_elsewhere" }] }

      outcome = tk_claim_answer_client(described_class::CONFLICT_STATUS, body).prepare(request)

      expect(outcome.state).to eq("refused")
      expect(outcome.conflicts).to eq([{ entry_id: request.entries.first, reason: "provisional_elsewhere" }])
    end
  end

  context "more tests 9" do
    it "a draft prepare over an entry the service holds only as retained is refused when another kept invoice's line claims that entry" do
      with_timekeeping_env(Timekeeping::UserToken::PRIVATE_KEY_ENV => timekeeping_key_pair.to_pem) do
        company = create(:company)
        invoice_client = create(:client, company:)
        user = create(:user, current_workspace_id: company.id)
        create(:employment, company:, user:)
        project = create(:project, client: invoice_client, billable: true)
        entry = create(:timesheet_entry, user:, project:, bill_status: "unbilled")
        fake = TimekeepingContract::FakeTimekeeping.new(token_public_key: timekeeping_key_pair.public_key)
        fake.add_entry(company_id: company.id, user_id: fake.add_user(company_id: company.id, role: "admin"),
                       project_id: fake.add_project(company_id: company.id), id: entry.id)
        client = described_class.new(http: TimekeepingContract::FakeClient.new(timekeeping: fake, relay: nil))
        # A discarded invoice left the entry retained at the service, which any
        # later invoice may take over.
        retainer = Invoices::ReservationRequest.new(
          company_id: company.id, invoice_id: 900_001, operation_id: SecureRandom.uuid,
          generation: fake.generation, disposition: "retained", entries: [entry.id]
        )
        expect(client.prepare(retainer).state).to eq("prepared")
        expect(client.commit(retainer).state).to eq("committed")
        # A live sent invoice then billed the entry through a line; it sent no reservation.
        sent = create(:invoice, company:, client: invoice_client, status: :sent)
        create(:invoice_line_item, invoice: sent, timesheet_entry_id: entry.id, rate: 100, quantity: 60)
        InvoiceEntryHolding.where(company_id: company.id, invoice_id: sent.id).delete_all
        draft = create(:invoice, company:, client: invoice_client)
        request = Invoices::ReservationRequest.new(
          company_id: company.id, invoice_id: draft.id, operation_id: SecureRandom.uuid,
          generation: fake.generation, disposition: "active", entries: [entry.id]
        )

        # "In the timekeeping owner state, a draft prepare for an entry claimed only by a kept (sent after cutover) invoice's lines or holdings is refused, and the KTD9 example passes in the timekeeping state."
        # The retained row must not hide the sent invoice's line claim.
        outcome = client.prepare(request)

        expect(outcome.state).to eq("refused")
        expect(outcome.conflicts).to eq([{ entry_id: entry.id, reason: "on_another_invoice" }])
      end
    end
  end

  context "more tests 20" do
    it "a prepared answer over an entry another kept invoice claims is never accepted unchecked while another transaction holds its claim lock, and answers retryable claim_lock_busy without waiting" do
      company = create(:company)
      client_row = create(:client, company:)
      project = create(:project, client: client_row, billable: true)
      user = create(:user, current_workspace_id: company.id)
      entry = create(:timesheet_entry, user:, project:, bill_status: "unbilled")
      sent = create(:invoice, company:, client: client_row, status: :sent)
      create(:invoice_line_item, invoice: sent, timesheet_entry_id: entry.id, rate: 100, quantity: 60)
      InvoiceEntryHolding.where(company_id: company.id, invoice_id: sent.id).delete_all
      draft = create(:invoice, company:, client: client_row)
      request = Invoices::ReservationRequest.new(
        company_id: company.id, invoice_id: draft.id, operation_id: SecureRandom.uuid,
        generation: 2, disposition: "active", entries: [entry.id]
      )
      answer = Struct.new(:status, :body)
      http = lambda do |_method, _path, headers:, body:|
        answer.new(200, { "state" => "prepared",
                          "entries" => [{ described_class::ENTRY_ID_FIELD => entry.id,
                                          described_class::ENTRY_COMPANY_FIELD => company.id }] })
      end
      key = Invoices::OtherInvoiceClaimCheck.lock_key(company.id, entry.id)
      lock_sql = ->(function) { ApplicationRecord.sanitize_sql_array(["SELECT #{function}(hashtextextended(?, 0))", key]) }

      # "If confirmed, handle unavailable locks without accepting an unchecked prepare, and retain abort cleanup for provisional reservations."
      # The entry is already claimed by a kept sent invoice, so an accepted
      # prepare that skipped the claim check would let the entry be billed twice.
      outcome = InvoiceOperationsRecord.with_connection do |other_connection|
        other_connection.select_value(lock_sql.call("pg_advisory_lock"))
        ApplicationRecord.transaction do
          ApplicationRecord.connection.execute("SET LOCAL lock_timeout = '2s'")
          described_class.new(http:, credential: ->(**) { "token" }).prepare(request)
        end
      ensure
        other_connection.select_value(lock_sql.call("pg_advisory_unlock"))
      end

      expect(outcome.state).not_to eq("prepared")
      expect(outcome.state).to eq("retryable")
      expect(outcome.reason).to eq("claim_lock_busy")
      expect(described_class::CLAIM_LOCK_BUSY_REASON).to eq("claim_lock_busy")
      expect(outcome.conflicts).to eq([])
    end
  end

  context "more tests 21" do
    it "a prepared answer that lists the entry under another company is still refused not_found, not made retryable, while another transaction holds its claim lock" do
      company = create(:company)
      other_company = create(:company)
      client_row = create(:client, company:)
      project = create(:project, client: client_row, billable: true)
      user = create(:user, current_workspace_id: company.id)
      entry = create(:timesheet_entry, user:, project:, bill_status: "unbilled")
      draft = create(:invoice, company:, client: client_row)
      request = Invoices::ReservationRequest.new(
        company_id: company.id, invoice_id: draft.id, operation_id: SecureRandom.uuid,
        generation: 2, disposition: "active", entries: [entry.id]
      )
      answer = Struct.new(:status, :body)
      # The service claims to hold the entry under a different company; the
      # company check must refuse it whatever the claim lock's state, so a busy
      # lock never turns a cross-company answer into something a retry accepts.
      http = lambda do |_method, _path, headers:, body:|
        answer.new(200, { "state" => "prepared",
                          "entries" => [{ described_class::ENTRY_ID_FIELD => entry.id,
                                          described_class::ENTRY_COMPANY_FIELD => other_company.id }] })
      end
      key = Invoices::OtherInvoiceClaimCheck.lock_key(company.id, entry.id)
      lock_sql = ->(function) { ApplicationRecord.sanitize_sql_array(["SELECT #{function}(hashtextextended(?, 0))", key]) }

      outcome = InvoiceOperationsRecord.with_connection do |other_connection|
        other_connection.select_value(lock_sql.call("pg_advisory_lock"))
        ApplicationRecord.transaction do
          ApplicationRecord.connection.execute("SET LOCAL lock_timeout = '2s'")
          described_class.new(http:, credential: ->(**) { "token" }).prepare(request)
        end
      ensure
        other_connection.select_value(lock_sql.call("pg_advisory_unlock"))
      end

      expect(outcome.state).to eq("refused")
      expect(outcome.conflicts).to eq([{ entry_id: entry.id, reason: "not_found" }])
    end
  end

  context "more tests 22" do
    it "crossing sent-invoice admissions and accepted draft prepares end without a deadlock, persist no draft holding, and deliver each draft's abort exactly once", committed_data: true do
      company = create(:company)
      invoice_client = create(:client, company:)
      user = create(:user, current_workspace_id: company.id)
      project = create(:project, client: invoice_client, billable: true)
      entries = Array.new(2) { create(:timesheet_entry, user:, project:, bill_status: "unbilled") }
      drafts = Array.new(2) { create(:invoice, company:, client: invoice_client) }
      sents = Array.new(2) { create(:invoice, company:, client: invoice_client, status: :sent) }
      InvoiceEntryHolding.where(company_id: company.id, invoice_id: (drafts + sents).map(&:id)).delete_all
      request_for = lambda do |invoice, entry|
        Invoices::ReservationRequest.new(
          company_id: company.id, invoice_id: invoice.id, operation_id: SecureRandom.uuid,
          generation: TimekeepingOwnership.current.generation, disposition: "active", entries: [entry.id]
        )
      end

      # A service that holds a provisional reservation after prepare and reports
      # it aborted once the abort for that operation has arrived.
      aborted = Set.new
      abort_calls = []
      mutex = Mutex.new
      answer = Struct.new(:status, :body)
      http = lambda do |_method, path, body:, **|
        if path.end_with?("/reservations/abort")
          mutex.synchronize do
            aborted << body["operation_id"]
            abort_calls << body["operation_id"]
          end
          answer.new(200, { "dropped" => 1 })
        else
          state = mutex.synchronize { aborted.include?(body["operation_id"]) } ? "aborted" : "prepared"
          listed = body["entries"].map do |id|
            { described_class::ENTRY_ID_FIELD => id, described_class::ENTRY_COMPANY_FIELD => company.id }
          end
          answer.new(200, { "operation_id" => body["operation_id"], "state" => state, "entries" => listed })
        end
      end
      client = described_class.new(http:, credential: ->(**) { "token" })

      # Each save admits its own sent invoice's entry, then prepares a draft over
      # the entry the other save admitted.
      draft_requests = [request_for.call(drafts[0], entries[1]), request_for.call(drafts[1], entries[0])]
      admitted = Queue.new
      prepared = Queue.new
      go = [Queue.new, Queue.new]
      finish = [Queue.new, Queue.new]
      save = lambda do |index|
        ApplicationRecord.transaction do
          client.admit(request_for.call(sents[index], entries[index]))
          admitted << index
          raise "the save was never released" if go[index].pop(timeout: 10).nil?

          error = nil
          begin
            Invoices::OperationCoordinator.new(reservations: client)
              .call(draft_requests[index], holding: { entry_ids: draft_requests[index].entries, disposition: "active" })
          rescue Invoices::OperationErrors::Retryable, Invoices::OperationErrors::Refused => caught
            error = caught
          end
          # Neither save rolls back until both have prepared, so neither can free
          # a lock before the other one tries it.
          prepared << index
          finish[index].pop(timeout: 10)
          raise error if error
        end
        :saved
      end
      threads = [0, 1].map do |index|
        committed_data_thread do
          save.call(index)
        rescue StandardError => error
          error
        end
      end

      begin
        2.times { admitted.pop(timeout: 10) }
        go.each { |queue| queue << true }
        2.times { prepared.pop(timeout: 15) }
        finish.each { |queue| queue << true }
        results = threads.map { |thread| thread.join(30) && thread.value }
      ensure
        stop_committed_data_threads(*threads)
      end

      # "A two-connection test, where each transaction admits a sent invoice over one entry and then prepares a draft with an accepted answer over the entry the other one admitted, ends in a controlled refusal or retryable result instead of ActiveRecord::Deadlocked, and abort cleanup for the provisional reservation still runs."
      expect(results.grep(ActiveRecord::Deadlocked)).to eq([])
      expect(results.map(&:class)).to eq([Invoices::OperationErrors::PrepareRetryable] * 2)
      expect(results.map(&:message)).to eq(%w[claim_lock_busy claim_lock_busy])

      # Neither rolled-back save leaves a draft holding behind.
      expect(InvoiceEntryHolding.where(company_id: company.id, invoice_id: drafts.map(&:id))).not_to exist

      draft_requests.each do |request|
        intent_state = InvoiceOperationIntent.where(company_id: company.id, operation_id: request.operation_id).pick(:state)
        expect(intent_state).to eq("failed")
        expect(InvoiceOperationOutboxItem.where(company_id: company.id, operation_id: request.operation_id, kind: "commit"))
          .not_to exist
        abort_items = InvoiceOperationOutboxItem.where(company_id: company.id, operation_id: request.operation_id, kind: "abort")
        expect(abort_items.count).to eq(1)
        expect(abort_items.first.delivered_at).to be_present
      end
      expect(abort_calls.sort).to eq(draft_requests.map(&:operation_id).sort)

      # Delivering a delivered abort row again sends no second abort.
      draft_requests.each do |request|
        item_id = InvoiceOperationOutboxItem.where(company_id: company.id, operation_id: request.operation_id, kind: "abort").pick(:id)
        DeliverInvoiceOperationJob.perform_now(item_id, reservations: client)
      end
      expect(abort_calls.sort).to eq(draft_requests.map(&:operation_id).sort)
    end
  end

  context "more tests 23" do
    it "an accepted draft prepare whose claim lock another connection holds is never settled, fails its intent, and delivers one abort", committed_data: true do
      company = create(:company)
      invoice_client = create(:client, company:)
      user = create(:user, current_workspace_id: company.id)
      project = create(:project, client: invoice_client, billable: true)
      entry = create(:timesheet_entry, user:, project:, bill_status: "unbilled")
      draft = create(:invoice, company:, client: invoice_client)
      InvoiceEntryHolding.where(company_id: company.id, invoice_id: draft.id).delete_all
      request = Invoices::ReservationRequest.new(
        company_id: company.id, invoice_id: draft.id, operation_id: SecureRandom.uuid,
        generation: TimekeepingOwnership.current.generation, disposition: "active", entries: [entry.id]
      )

      aborted = Set.new
      abort_calls = []
      answer = Struct.new(:status, :body)
      http = lambda do |_method, path, body:, **|
        if path.end_with?("/reservations/abort")
          aborted << body["operation_id"]
          abort_calls << body["operation_id"]
          answer.new(200, { "dropped" => 1 })
        else
          state = aborted.include?(body["operation_id"]) ? "aborted" : "prepared"
          listed = body["entries"].map do |id|
            { described_class::ENTRY_ID_FIELD => id, described_class::ENTRY_COMPANY_FIELD => company.id }
          end
          answer.new(200, { "operation_id" => body["operation_id"], "state" => state, "entries" => listed })
        end
      end
      client = described_class.new(http:, credential: ->(**) { "token" })
      key = Invoices::OtherInvoiceClaimCheck.lock_key(company.id, entry.id)
      lock_sql = ->(function) { ApplicationRecord.sanitize_sql_array(["SELECT #{function}(hashtextextended(?, 0))", key]) }

      error = nil
      InvoiceOperationsRecord.with_connection do |other_connection|
        other_connection.select_value(lock_sql.call("pg_advisory_lock"))
        begin
          ApplicationRecord.transaction do
            # A wait on the held lock fails fast instead of hanging the example.
            ApplicationRecord.connection.execute("SET LOCAL lock_timeout = '2s'")
            Invoices::OperationCoordinator.new(reservations: client)
              .call(request, holding: { entry_ids: [entry.id], disposition: "active" })
          end
        rescue StandardError => caught
          error = caught
        ensure
          other_connection.select_value(lock_sql.call("pg_advisory_unlock"))
        end
      end

      # "If confirmed, handle unavailable locks without accepting an unchecked prepare, and retain abort cleanup for provisional reservations."
      expect(error).to be_a(Invoices::OperationErrors::PrepareRetryable)
      expect(error.message).to eq(described_class::CLAIM_LOCK_BUSY_REASON)
      expect(InvoiceEntryHolding.where(company_id: company.id, invoice_id: draft.id)).not_to exist
      expect(InvoiceOperationOutboxItem.where(company_id: company.id, operation_id: request.operation_id, kind: "commit"))
        .not_to exist
      expect(InvoiceOperationIntent.where(company_id: company.id, operation_id: request.operation_id).pick(:state))
        .to eq("failed")
      abort_items = InvoiceOperationOutboxItem.where(company_id: company.id, operation_id: request.operation_id, kind: "abort")
      expect(abort_items.count).to eq(1)
      expect(abort_items.first.delivered_at).to be_present
      expect(abort_calls).to eq([request.operation_id])
    end
  end

  context "more tests 31", "a committed answer beside a busy claim lock" do
    # No answer waits for a claim lock. The coordinator never settles a committed answer, so it keeps its state for
    # reconciliation; what must change is that it no longer waits on the lock.
    it "a committed answer whose claim lock another transaction holds comes back committed without waiting on the lock" do
      company = create(:company)
      client_row = create(:client, company:)
      project = create(:project, client: client_row, billable: true)
      user = create(:user, current_workspace_id: company.id)
      entry = create(:timesheet_entry, user:, project:, bill_status: "unbilled")
      draft = create(:invoice, company:, client: client_row)
      request = Invoices::ReservationRequest.new(
        company_id: company.id, invoice_id: draft.id, operation_id: SecureRandom.uuid,
        generation: 2, disposition: "active", entries: [entry.id]
      )
      answer = Struct.new(:status, :body)
      http = lambda do |_method, _path, headers:, body:|
        answer.new(200, { "state" => "committed",
                          "entries" => [{ described_class::ENTRY_ID_FIELD => entry.id,
                                          described_class::ENTRY_COMPANY_FIELD => company.id }] })
      end
      key = Invoices::OtherInvoiceClaimCheck.lock_key(company.id, entry.id)
      lock_sql = ->(function) { ApplicationRecord.sanitize_sql_array(["SELECT #{function}(hashtextextended(?, 0))", key]) }

      outcome = InvoiceOperationsRecord.with_connection do |other_connection|
        other_connection.select_value(lock_sql.call("pg_advisory_lock"))
        ApplicationRecord.transaction do
          ApplicationRecord.connection.execute("SET LOCAL lock_timeout = '2s'")
          described_class.new(http:, credential: ->(**) { "token" }).prepare(request)
        end
      ensure
        other_connection.select_value(lock_sql.call("pg_advisory_unlock"))
      end

      expect(outcome.state).to eq("committed")
      expect(outcome.state).not_to eq("prepared")
    end
  end

  context "more tests 6" do
    it "crossing draft prepares followed by sent-invoice admissions over each other's entry end retryable without a deadlock, persist no draft holding, and deliver each draft's abort exactly once", committed_data: true do
      company = create(:company)
      invoice_client = create(:client, company:)
      user = create(:user, current_workspace_id: company.id)
      project = create(:project, client: invoice_client, billable: true)
      entries = Array.new(2) { create(:timesheet_entry, user:, project:, bill_status: "unbilled") }
      drafts = Array.new(2) { create(:invoice, company:, client: invoice_client) }
      sents = Array.new(2) { create(:invoice, company:, client: invoice_client, status: :sent) }
      InvoiceEntryHolding.where(company_id: company.id, invoice_id: (drafts + sents).map(&:id)).delete_all
      request_for = lambda do |invoice, entry|
        Invoices::ReservationRequest.new(
          company_id: company.id, invoice_id: invoice.id, operation_id: SecureRandom.uuid,
          generation: TimekeepingOwnership.current.generation, disposition: "active", entries: [entry.id]
        )
      end

      # A service that holds a provisional reservation after prepare and reports
      # it aborted once the abort for that operation has arrived.
      aborted = Set.new
      abort_calls = []
      mutex = Mutex.new
      answer = Struct.new(:status, :body)
      http = lambda do |_method, path, body:, **|
        if path.end_with?("/reservations/abort")
          mutex.synchronize do
            aborted << body["operation_id"]
            abort_calls << body["operation_id"]
          end
          answer.new(200, { "dropped" => 1 })
        else
          state = mutex.synchronize { aborted.include?(body["operation_id"]) } ? "aborted" : "prepared"
          listed = body["entries"].map do |id|
            { described_class::ENTRY_ID_FIELD => id, described_class::ENTRY_COMPANY_FIELD => company.id }
          end
          answer.new(200, { "operation_id" => body["operation_id"], "state" => state, "entries" => listed })
        end
      end
      client = described_class.new(http:, credential: ->(**) { "token" })

      # Each save prepares a draft over its own entry, then admits its sent
      # invoice over the entry the other save prepared.
      draft_requests = [request_for.call(drafts[0], entries[0]), request_for.call(drafts[1], entries[1])]
      prepared = Queue.new
      admitted = Queue.new
      go = [Queue.new, Queue.new]
      finish = [Queue.new, Queue.new]
      save = lambda do |index|
        ApplicationRecord.transaction do
          Invoices::OperationCoordinator.new(reservations: client)
            .call(draft_requests[index], holding: { entry_ids: draft_requests[index].entries, disposition: "active" })
          prepared << index
          raise "the save was never released" if go[index].pop(timeout: 10).nil?

          error = nil
          begin
            outcome = client.admit(request_for.call(sents[index], entries[1 - index]))
            Invoices::ReservationBoundary.raise_unless_admitted!(outcome)
          rescue Invoices::OperationErrors::Retryable, Invoices::OperationErrors::Refused => caught
            error = caught
          end
          # Neither save rolls back until both have run admit, so neither frees a
          # claim lock before the other one tries it.
          admitted << index
          finish[index].pop(timeout: 10)
          raise error if error
        end
        :saved
      end
      threads = [0, 1].map do |index|
        committed_data_thread do
          save.call(index)
        rescue StandardError => error
          error
        end
      end

      begin
        2.times { prepared.pop(timeout: 10) }
        go.each { |queue| queue << true }
        2.times { admitted.pop(timeout: 15) }
        finish.each { |queue| queue << true }
        results = threads.map { |thread| thread.join(30) && thread.value }
      ensure
        finish.each { |queue| queue << true }
        stop_committed_data_threads(*threads)
      end

      # "A two-connection spec where each save first prepares a draft and then admits a sent invoice over the entry the other one prepared ends in a controlled refusal or retryable result instead of ActiveRecord::Deadlocked."
      expect(results.grep(ActiveRecord::Deadlocked)).to eq([])
      expect(results.map(&:class)).to eq([Invoices::OperationErrors::PrepareRetryable] * 2)
      expect(results.map(&:message)).to eq(%w[claim_lock_busy claim_lock_busy])

      # Neither rolled-back save leaves a draft holding behind.
      expect(InvoiceEntryHolding.where(company_id: company.id, invoice_id: drafts.map(&:id))).not_to exist

      draft_requests.each do |request|
        intent_state = InvoiceOperationIntent.where(company_id: company.id, operation_id: request.operation_id).pick(:state)
        expect(intent_state).to eq("failed")
        expect(InvoiceOperationOutboxItem.where(company_id: company.id, operation_id: request.operation_id, kind: "commit"))
          .not_to exist
        abort_items = InvoiceOperationOutboxItem.where(company_id: company.id, operation_id: request.operation_id, kind: "abort")
        expect(abort_items.count).to eq(1)
        expect(abort_items.first.delivered_at).to be_present
      end
      expect(abort_calls.sort).to eq(draft_requests.map(&:operation_id).sort)

      # Delivering a delivered abort row again sends no second abort.
      draft_requests.each do |request|
        item_id = InvoiceOperationOutboxItem.where(company_id: company.id, operation_id: request.operation_id, kind: "abort").pick(:id)
        DeliverInvoiceOperationJob.perform_now(item_id, reservations: client)
      end
      expect(abort_calls.sort).to eq(draft_requests.map(&:operation_id).sort)
    end
  end

  context "more tests 7" do
    it "crossing draft prepares then sent-invoice admissions end in retryable claim_lock_busy without a deadlock, persist no draft holding, and deliver each draft's abort exactly once", committed_data: true do
      company = create(:company)
      invoice_client = create(:client, company:)
      user = create(:user, current_workspace_id: company.id)
      project = create(:project, client: invoice_client, billable: true)
      entries = Array.new(2) { create(:timesheet_entry, user:, project:, bill_status: "unbilled") }
      drafts = Array.new(2) { create(:invoice, company:, client: invoice_client) }
      sents = Array.new(2) { create(:invoice, company:, client: invoice_client, status: :sent) }
      InvoiceEntryHolding.where(company_id: company.id, invoice_id: (drafts + sents).map(&:id)).delete_all
      request_for = lambda do |invoice, entry|
        Invoices::ReservationRequest.new(
          company_id: company.id, invoice_id: invoice.id, operation_id: SecureRandom.uuid,
          generation: TimekeepingOwnership.current.generation, disposition: "active", entries: [entry.id]
        )
      end

      # A service that holds a provisional reservation after prepare and reports
      # it aborted once the abort for that operation has arrived.
      aborted = Set.new
      abort_calls = []
      mutex = Mutex.new
      answer = Struct.new(:status, :body)
      http = lambda do |_method, path, body:, **|
        if path.end_with?("/reservations/abort")
          mutex.synchronize do
            aborted << body["operation_id"]
            abort_calls << body["operation_id"]
          end
          answer.new(200, { "dropped" => 1 })
        else
          state = mutex.synchronize { aborted.include?(body["operation_id"]) } ? "aborted" : "prepared"
          listed = body["entries"].map do |id|
            { described_class::ENTRY_ID_FIELD => id, described_class::ENTRY_COMPANY_FIELD => company.id }
          end
          answer.new(200, { "operation_id" => body["operation_id"], "state" => state, "entries" => listed })
        end
      end
      client = described_class.new(http:, credential: ->(**) { "token" })

      # Each save prepares a draft over its own entry, then admits a sent invoice
      # over the entry the other save prepared.
      draft_requests = [request_for.call(drafts[0], entries[0]), request_for.call(drafts[1], entries[1])]
      admit_requests = [request_for.call(sents[0], entries[1]), request_for.call(sents[1], entries[0])]
      prepared = Queue.new
      admitted = Queue.new
      go = [Queue.new, Queue.new]
      finish = [Queue.new, Queue.new]
      save = lambda do |index|
        ApplicationRecord.transaction do
          Invoices::OperationCoordinator.new(reservations: client)
            .call(draft_requests[index], holding: { entry_ids: draft_requests[index].entries, disposition: "active" })
          prepared << index
          raise "the save was never released" if go[index].pop(timeout: 10).nil?

          error = nil
          begin
            Invoices::ReservationBoundary.raise_unless_admitted!(client.admit(admit_requests[index]))
          rescue Invoices::OperationErrors::Retryable, Invoices::OperationErrors::Refused => caught
            error = caught
          end
          # Neither save rolls back until both have admitted, so neither frees a
          # claim lock before the other one tries it.
          admitted << index
          finish[index].pop(timeout: 10)
          raise error if error
        end
        :saved
      end
      threads = [0, 1].map do |index|
        committed_data_thread do
          save.call(index)
        rescue StandardError => error
          error
        end
      end

      begin
        2.times { prepared.pop(timeout: 10) }
        go.each { |queue| queue << true }
        2.times { admitted.pop(timeout: 15) }
        finish.each { |queue| queue << true }
        results = threads.map { |thread| thread.join(30) && thread.value }
      ensure
        stop_committed_data_threads(*threads)
      end

      # "A two-connection spec where each save first prepares a draft and then admits a sent invoice over the entry the other one prepared ends in a controlled refusal or retryable result instead of ActiveRecord::Deadlocked."
      expect(results.grep(ActiveRecord::Deadlocked)).to eq([])
      expect(results.map(&:class)).to eq([Invoices::OperationErrors::PrepareRetryable] * 2)
      expect(results.map(&:message)).to eq(%w[claim_lock_busy claim_lock_busy])

      # Neither rolled-back save leaves a draft holding behind.
      expect(InvoiceEntryHolding.where(company_id: company.id, invoice_id: drafts.map(&:id))).not_to exist

      draft_requests.each do |request|
        intent_state = InvoiceOperationIntent.where(company_id: company.id, operation_id: request.operation_id).pick(:state)
        expect(intent_state).to eq("failed")
        expect(InvoiceOperationOutboxItem.where(company_id: company.id, operation_id: request.operation_id, kind: "commit"))
          .not_to exist
        abort_items = InvoiceOperationOutboxItem.where(company_id: company.id, operation_id: request.operation_id, kind: "abort")
        expect(abort_items.count).to eq(1)
        expect(abort_items.first.delivered_at).to be_present
      end
      expect(abort_calls.sort).to eq(draft_requests.map(&:operation_id).sort)

      # Delivering a delivered abort row again sends no second abort.
      draft_requests.each do |request|
        item_id = InvoiceOperationOutboxItem.where(company_id: company.id, operation_id: request.operation_id, kind: "abort").pick(:id)
        DeliverInvoiceOperationJob.perform_now(item_id, reservations: client)
      end
      expect(abort_calls.sort).to eq(draft_requests.map(&:operation_id).sort)
    end
  end

  context "more tests 8" do
    it "admit answers retryable claim_lock_busy without a service request when the injected claim check finds a claim lock busy" do
      company = create(:company)
      invoice_client = create(:client, company:)
      user = create(:user, current_workspace_id: company.id)
      project = create(:project, client: invoice_client, billable: true)
      entry = create(:timesheet_entry, user:, project:, bill_status: "unbilled")
      sent = create(:invoice, company:, client: invoice_client, status: :sent)
      request = Invoices::ReservationRequest.new(
        company_id: company.id, invoice_id: sent.id, operation_id: SecureRandom.uuid,
        generation: TimekeepingOwnership.current.generation, disposition: "active", entries: [entry.id]
      )
      sent_requests = []
      http = lambda do |method, path, headers:, body: nil|
        sent_requests << [method, path]
        TimekeepingContract::Response.new(status: 500, body: {})
      end
      # Stands in for a claim check that met a claim lock another transaction holds.
      busy_claim_check = Object.new
      asked = []
      busy_claim_check.define_singleton_method(:conflicts) do |checked, wait: true|
        asked << [checked.entries, wait]
        nil
      end
      client = described_class.new(http:, credential: ->(**) { "unused" }, claim_check: busy_claim_check)

      outcome = ApplicationRecord.transaction { client.admit(request) }

      expect([outcome.state, outcome.reason]).to eq(%w[retryable claim_lock_busy])
      expect(outcome.state).not_to eq("prepared")
      expect(asked).to eq([[[entry.id], false]])
      expect(sent_requests).to eq([])
    end
  end

  context "more tests 24" do
    it "crossing draft prepares followed by sent-invoice admissions over the entry the other save prepared end in claim_lock_busy on both saves instead of a deadlock, and deliver each draft's abort exactly once", committed_data: true do
      company = create(:company)
      invoice_client = create(:client, company:)
      user = create(:user, current_workspace_id: company.id)
      project = create(:project, client: invoice_client, billable: true)
      entries = Array.new(2) { create(:timesheet_entry, user:, project:, bill_status: "unbilled") }
      drafts = Array.new(2) { create(:invoice, company:, client: invoice_client) }
      sents = Array.new(2) { create(:invoice, company:, client: invoice_client, status: :sent) }
      InvoiceEntryHolding.where(company_id: company.id, invoice_id: (drafts + sents).map(&:id)).delete_all
      request_for = lambda do |invoice, entry|
        Invoices::ReservationRequest.new(
          company_id: company.id, invoice_id: invoice.id, operation_id: SecureRandom.uuid,
          generation: TimekeepingOwnership.current.generation, disposition: "active", entries: [entry.id]
        )
      end

      # A service that answers prepared until the operation's abort arrives.
      aborted = Set.new
      abort_calls = []
      mutex = Mutex.new
      answer = Struct.new(:status, :body)
      http = lambda do |_method, path, body:, **|
        if path.end_with?("/reservations/abort")
          mutex.synchronize do
            aborted << body["operation_id"]
            abort_calls << body["operation_id"]
          end
          answer.new(200, { "dropped" => 1 })
        else
          state = mutex.synchronize { aborted.include?(body["operation_id"]) } ? "aborted" : "prepared"
          listed = body["entries"].map do |id|
            { described_class::ENTRY_ID_FIELD => id, described_class::ENTRY_COMPANY_FIELD => company.id }
          end
          answer.new(200, { "operation_id" => body["operation_id"], "state" => state, "entries" => listed })
        end
      end
      client = described_class.new(http:, credential: ->(**) { "token" })

      # Save i prepares a draft over entries[i], then admits a sent invoice over
      # the entry the other save prepared.
      draft_requests = [request_for.call(drafts[0], entries[0]), request_for.call(drafts[1], entries[1])]
      prepared = Queue.new
      admitted = Queue.new
      go = [Queue.new, Queue.new]
      finish = [Queue.new, Queue.new]
      save = lambda do |index|
        ApplicationRecord.transaction do
          Invoices::OperationCoordinator.new(reservations: client)
            .call(draft_requests[index], holding: { entry_ids: draft_requests[index].entries, disposition: "active" })
          prepared << index
          raise "the save was never released" if go[index].pop(timeout: 10).nil?

          error = nil
          begin
            outcome = client.admit(request_for.call(sents[index], entries[1 - index]))
            Invoices::ReservationBoundary.raise_unless_admitted!(outcome)
          rescue StandardError => caught
            error = caught
          end
          # Neither save rolls back until both have run admit, so neither frees a
          # lock before the other one asks for it.
          admitted << index
          finish[index].pop(timeout: 10)
          raise error if error
        end
        :saved
      end
      threads = [0, 1].map do |index|
        committed_data_thread do
          save.call(index)
        rescue StandardError => error
          error
        end
      end

      begin
        2.times { prepared.pop(timeout: 10) }
        go.each { |queue| queue << true }
        2.times { admitted.pop(timeout: 15) }
        finish.each { |queue| queue << true }
        results = threads.map { |thread| thread.join(30) && thread.value }
      ensure
        stop_committed_data_threads(*threads)
      end

      # "A two-connection spec where each save first prepares a draft and then admits a sent invoice over the entry the other one prepared ends in a controlled refusal or retryable result instead of ActiveRecord::Deadlocked."
      expect(results.grep(ActiveRecord::Deadlocked)).to eq([])
      expect(results.map(&:class)).to eq([Invoices::OperationErrors::PrepareRetryable] * 2)
      expect(results.map(&:message)).to eq(%w[claim_lock_busy claim_lock_busy])

      # A retryable save must leave nothing a resend could duplicate.
      expect(InvoiceEntryHolding.where(company_id: company.id, invoice_id: drafts.map(&:id))).not_to exist
      draft_requests.each do |request|
        expect(InvoiceOperationIntent.where(company_id: company.id, operation_id: request.operation_id).pick(:state))
          .to eq("failed")
        expect(InvoiceOperationOutboxItem.where(company_id: company.id, operation_id: request.operation_id, kind: "commit"))
          .not_to exist
        abort_items = InvoiceOperationOutboxItem.where(company_id: company.id, operation_id: request.operation_id, kind: "abort")
        expect(abort_items.count).to eq(1)
        expect(abort_items.first.delivered_at).to be_present
      end
      expect(abort_calls.sort).to eq(draft_requests.map(&:operation_id).sort)

      # Delivering a delivered abort row again sends no second abort.
      draft_requests.each do |request|
        item_id = InvoiceOperationOutboxItem.where(company_id: company.id, operation_id: request.operation_id, kind: "abort").pick(:id)
        DeliverInvoiceOperationJob.perform_now(item_id, reservations: client)
      end
      expect(abort_calls.sort).to eq(draft_requests.map(&:operation_id).sort)
    end
  end

  context "more tests 25" do
    it "two saves that each admit two sent invoices over the same two entries in opposite order answer claim_lock_busy instead of deadlocking", committed_data: true do
      company = create(:company)
      invoice_client = create(:client, company:)
      user = create(:user, current_workspace_id: company.id)
      project = create(:project, client: invoice_client, billable: true)
      entries = Array.new(2) { create(:timesheet_entry, user:, project:, bill_status: "unbilled") }
      sents = Array.new(4) { create(:invoice, company:, client: invoice_client, status: :sent) }
      InvoiceEntryHolding.where(company_id: company.id, invoice_id: sents.map(&:id)).delete_all
      request_for = lambda do |invoice, entry|
        Invoices::ReservationRequest.new(
          company_id: company.id, invoice_id: invoice.id, operation_id: SecureRandom.uuid,
          generation: TimekeepingOwnership.current.generation, disposition: "active", entries: [entry.id]
        )
      end
      unused_http = ->(*, **) { raise "admit must send no request" }
      client = described_class.new(http: unused_http, credential: ->(**) { "unused" })

      first_admitted = Queue.new
      second_admitted = Queue.new
      go = [Queue.new, Queue.new]
      finish = [Queue.new, Queue.new]
      save = lambda do |index|
        ApplicationRecord.transaction do
          Invoices::ReservationBoundary.raise_unless_admitted!(client.admit(request_for.call(sents[index], entries[index])))
          first_admitted << index
          raise "the save was never released" if go[index].pop(timeout: 10).nil?

          error = nil
          begin
            outcome = client.admit(request_for.call(sents[index + 2], entries[1 - index]))
            Invoices::ReservationBoundary.raise_unless_admitted!(outcome)
          rescue StandardError => caught
            error = caught
          end
          # Hold the claim lock taken by the first admit until both saves ran
          # their second one.
          second_admitted << index
          finish[index].pop(timeout: 10)
          raise error if error
        end
        :saved
      end
      threads = [0, 1].map do |index|
        committed_data_thread do
          save.call(index)
        rescue StandardError => error
          error
        end
      end

      begin
        2.times { first_admitted.pop(timeout: 10) }
        go.each { |queue| queue << true }
        2.times { second_admitted.pop(timeout: 15) }
        finish.each { |queue| queue << true }
        results = threads.map { |thread| thread.join(30) && thread.value }
      ensure
        stop_committed_data_threads(*threads)
      end

      # Admit tries its claim locks without waiting, so an admit-then-admit
      # crossing also ends in a controlled retryable result instead of
      # ActiveRecord::Deadlocked.
      expect(results.grep(ActiveRecord::Deadlocked)).to eq([])
      expect(results.map(&:class)).to eq([Invoices::OperationErrors::PrepareRetryable] * 2)
      expect(results.map(&:message)).to eq(%w[claim_lock_busy claim_lock_busy])
    end
  end
end

RSpec.describe Timekeeping::ReservationClient do
  it "a prepare whose service token cannot be minted answers retryable and sends no request, not even with the shared token" do
    fake = TimekeepingContract::FakeTimekeeping.new(token_public_key: timekeeping_key_pair.public_key)
    fake.generation = 4
    company_id = fake.add_company
    user_id = fake.add_user(company_id:, role: "admin")
    project_id = fake.add_project(company_id:)
    entry = fake.add_entry(company_id:, user_id:, project_id:)
    request = Invoices::ReservationRequest.new(
      company_id:, invoice_id: 301, operation_id: SecureRandom.uuid,
      generation: 4, disposition: "active", entries: [entry["id"]]
    )

    # With no private key the default credential cannot mint a token.
    with_timekeeping_env(Timekeeping::UserToken::PRIVATE_KEY_ENV => nil) do
      with_timekeeping_service_token do
        client = described_class.new(http: TimekeepingContract::FakeClient.new(timekeeping: fake, relay: nil))

        outcome = client.prepare(request)

        # "Nothing outside this table maps to success."
        expect(outcome.state).to eq("retryable")
        # "The client never sends the shared `TIMEKEEPING_SERVICE_TOKEN` and never caches a token."
        expect(fake.requests).to be_empty
        expect(fake.entry_locked?(entry["id"])).to be(false)
      end
    end
  end
end

RSpec.describe Timekeeping::ReservationClient do
  around do |example|
    with_timekeeping_env(Timekeeping::UserToken::PRIVATE_KEY_ENV => timekeeping_key_pair.to_pem) { example.run }
  end

  it "a prepare that arrives after its abort reserves nothing, and a repeated abort changes nothing" do
    fake = TimekeepingContract::FakeTimekeeping.new(token_public_key: timekeeping_key_pair.public_key)
    company_id = fake.add_company
    user_id = fake.add_user(company_id:, role: "employee")
    project_id = fake.add_project(company_id:)
    entry_id = fake.add_entry(company_id:, user_id:, project_id:)["id"]
    client = described_class.new(http: TimekeepingContract::FakeClient.new(timekeeping: fake, relay: nil))
    request = Invoices::ReservationRequest.new(
      company_id:, invoice_id: 501, operation_id: SecureRandom.uuid,
      generation: fake.generation, disposition: "active", entries: [entry_id]
    )

    expect(client.abort(request).state).to eq("aborted")

    # "A prepare that arrives after its abort reserves nothing, including a delayed copy that arrives after a conflict clears"
    late = client.prepare(request)

    expect(late.state).to eq("aborted")
    expect(fake.entry_locked?(entry_id)).to be(false)
    expect(fake.reservations_for(entry_id)).to eq([])

    expect(client.abort(request).state).to eq("aborted")
    expect(fake.entry_locked?(entry_id)).to be(false)
    expect(fake.reservations_for(entry_id)).to eq([])
  end
end

RSpec.describe Timekeeping::ReservationClient do
  around do |example|
    with_timekeeping_env(Timekeeping::UserToken::PRIVATE_KEY_ENV => timekeeping_key_pair.to_pem) { example.run }
  end

  it "an abort refused by a conflict stays retryable until a delayed prepare copy sent after the conflict clears is aborted, leaving nothing reserved" do
    fake = TimekeepingContract::FakeTimekeeping.new(token_public_key: timekeeping_key_pair.public_key)
    company_id = fake.add_company
    user_id = fake.add_user(company_id:, role: "employee")
    project_id = fake.add_project(company_id:)
    entry_id = fake.add_entry(company_id:, user_id:, project_id:)["id"]
    client = described_class.new(http: TimekeepingContract::FakeClient.new(timekeeping: fake, relay: nil))
    build_request = lambda do |invoice_id|
      Invoices::ReservationRequest.new(
        company_id:, invoice_id:, operation_id: SecureRandom.uuid,
        generation: fake.generation, disposition: "active", entries: [entry_id]
      )
    end
    other = build_request.call(601)
    aborted_save = build_request.call(602)

    expect(client.prepare(other).state).to eq("prepared")

    # "A replay refused with 409 conflict stores nothing in the service, so a delayed copy could still reserve later. In that case abort answers retryable with reason `conflict`, and the row is retried until the abort makes the operation terminal."
    refused_abort = client.abort(aborted_save)
    expect(refused_abort.state).to eq("retryable")
    expect(refused_abort.reason).to eq("conflict")

    expect(client.abort(other).state).to eq("aborted")

    delayed_copy = client.prepare(aborted_save)
    expect(delayed_copy.state).to eq("prepared")
    expect(fake.entry_locked?(entry_id)).to be(true)

    expect(client.abort(aborted_save).state).to eq("aborted")
    expect(fake.entry_locked?(entry_id)).to be(false)
    expect(fake.reservations_for(entry_id)).to eq([])
  end

  it "the same holds when the conflicting holder is a committed invoice that later releases the entry" do
    fake = TimekeepingContract::FakeTimekeeping.new(token_public_key: timekeeping_key_pair.public_key)
    company_id = fake.add_company
    user_id = fake.add_user(company_id:, role: "admin")
    project_id = fake.add_project(company_id:)
    entry_id = fake.add_entry(company_id:, user_id:, project_id:)["id"]
    client = described_class.new(http: TimekeepingContract::FakeClient.new(timekeeping: fake, relay: nil))
    build = lambda do |invoice_id, entries|
      Invoices::ReservationRequest.new(
        company_id:, invoice_id:, operation_id: SecureRandom.uuid, generation: fake.generation,
        disposition: "active", entries:
      )
    end
    holder = build.call(900, [entry_id])
    expect(client.prepare(holder).state).to eq("prepared")
    expect(client.commit(holder).state).to eq("committed")
    request = build.call(501, [entry_id])

    # "In that case abort answers retryable with reason `conflict`, and the row is retried until the abort makes the operation terminal."
    refused_abort = client.abort(request)
    expect(refused_abort.state).to eq("retryable")
    expect(refused_abort.reason).to eq("conflict")

    # Invoice 900 commits again with no entries, which releases the entry.
    release = build.call(900, [])
    expect(client.prepare(release).state).to eq("prepared")
    expect(client.commit(release).state).to eq("committed")
    expect(fake.reservations_for(entry_id)).to eq([])

    expect(client.prepare(request).state).to eq("prepared")
    expect(fake.entry_locked?(entry_id)).to be(true)

    expect(client.abort(request).state).to eq("aborted")
    expect(fake.entry_locked?(entry_id)).to be(false)
    expect(fake.reservations_for(entry_id)).to eq([])
  end
end

RSpec.describe Timekeeping::ReservationClient do
  around do |example|
    with_timekeeping_env(Timekeeping::UserToken::PRIVATE_KEY_ENV => timekeeping_key_pair.to_pem) { example.run }
  end

  it "commit replays a byte-equal prepare in canonical entry order and a redelivered commit reserves nothing twice" do
    fake = TimekeepingContract::FakeTimekeeping.new(token_public_key: timekeeping_key_pair.public_key)
    company_id = fake.add_company
    user_id = fake.add_user(company_id:, role: "employee")
    project_id = fake.add_project(company_id:)
    first_entry = fake.add_entry(company_id:, user_id:, project_id:)["id"]
    second_entry = fake.add_entry(company_id:, user_id:, project_id:)["id"]
    client = described_class.new(http: TimekeepingContract::FakeClient.new(timekeeping: fake, relay: nil))
    request = Invoices::ReservationRequest.new(
      company_id:, invoice_id: 701, operation_id: SecureRandom.uuid,
      generation: fake.generation, disposition: "active", entries: [second_entry, first_entry]
    )

    expect(client.prepare(request).state).to eq("prepared")
    # "`commit` posts commit, then replays prepare and answers the replayed state."
    expect(client.commit(request).state).to eq("committed")
    expect(client.commit(request).state).to eq("committed")

    # "The replay body is built only from the request's stored fields, in canonical entry order. The fake answers `key_reused` to any other body."
    prepare_bodies = fake.requests.filter_map { |sent| sent[:body] if sent[:path].end_with?("/reservations/prepare") }
    expect(prepare_bodies.size).to be >= 2
    expect(prepare_bodies.uniq.size).to eq(1)
    expect(prepare_bodies.first["entries"]).to eq([first_entry, second_entry].sort)
    expect(prepare_bodies.first["generation"]).to eq(fake.generation)

    [first_entry, second_entry].each do |entry_id|
      expect(fake.reservations_for(entry_id)).to eq([{ "invoice_id" => 701, "state" => "committed" }])
      expect(fake.entry_locked?(entry_id)).to be(true)
    end
  end
end

RSpec.describe Timekeeping::ReservationClient do
  it "a prepare carrying a token minted for another company is refused by the service, answers retryable and reserves nothing" do
    with_timekeeping_env(Timekeeping::EntryApiClient::BASE_URL_ENV => "http://timekeeping.test",
                         Timekeeping::UserToken::PRIVATE_KEY_ENV => timekeeping_key_pair.to_pem) do
      fake = TimekeepingContract::FakeTimekeeping.new(token_public_key: timekeeping_key_pair.public_key)
      generation = TimekeepingOwnership.current.generation
      fake.generation = generation
      company = create(:company)
      other_company = create(:company)
      entry = fake.add_entry(company_id: company.id, user_id: 1, project_id: 1)
      wrong_company_credential = lambda do |company_id:, operation:|
        Timekeeping::ServiceToken.mint(company_id: other_company.id, operations: [operation])
      end
      client = described_class.new(http: TimekeepingContract::FakeClient.new(timekeeping: fake, relay: nil),
                                   credential: wrong_company_credential)
      request = Invoices::ReservationRequest.new(company_id: company.id, invoice_id: 601, operation_id: SecureRandom.uuid,
                                                 generation:, disposition: "active", entries: [entry["id"]])

      outcome = client.prepare(request)

      # "A 401, 403 or 404, an unknown status, or a missing or unknown state maps to retryable."
      # "Nothing outside this table maps to success."
      expect(outcome.state).to eq("retryable")
      expect(fake.requests.pluck(:path)).to eq(["/v1/companies/#{company.id}/reservations/prepare"])
      expect(fake.entry_locked?(entry["id"])).to be(false)
      expect(fake.reservations_for(entry["id"])).to eq([])
    end
  end
end

RSpec.describe Timekeeping::ReservationClient do
  it "a prepare for one company naming another company's entry is refused with not_found and leaves that entry unreserved" do
    with_timekeeping_env(Timekeeping::EntryApiClient::BASE_URL_ENV => "http://timekeeping.test",
                         Timekeeping::UserToken::PRIVATE_KEY_ENV => timekeeping_key_pair.to_pem) do
      fake = TimekeepingContract::FakeTimekeeping.new(token_public_key: timekeeping_key_pair.public_key)
      generation = TimekeepingOwnership.current.generation
      fake.generation = generation
      company = create(:company)
      other_company = create(:company)
      foreign_entry = fake.add_entry(company_id: other_company.id, user_id: 2, project_id: 2)
      client = described_class.new(http: TimekeepingContract::FakeClient.new(timekeeping: fake, relay: nil))
      request = Invoices::ReservationRequest.new(company_id: company.id, invoice_id: 701, operation_id: SecureRandom.uuid,
                                                 generation:, disposition: "active", entries: [foreign_entry["id"]])

      outcome = client.prepare(request)

      # "A 409 `conflict` maps to refused, with `[{entry_id:, reason:}]`."
      expect(outcome.state).to eq("refused")
      expect(outcome.conflicts).to eq([{ entry_id: foreign_entry["id"], reason: "not_found" }])
      expect(fake.entry_locked?(foreign_entry["id"])).to be(false)
      expect(fake.reservations_for(foreign_entry["id"])).to eq([])
    end
  end
end

RSpec.describe Timekeeping::ReservationClient, "prepare and commit" do
  let(:fake) { TimekeepingContract::FakeTimekeeping.new(token_public_key: timekeeping_key_pair.public_key) }
  let(:client) { described_class.new(http: TimekeepingContract::FakeClient.new(timekeeping: fake, relay: nil)) }
  let(:company_id) { fake.add_company }
  let(:entry_id) do
    user_id = fake.add_user(company_id:, role: "admin")
    fake.add_entry(company_id:, user_id:, project_id: fake.add_project(company_id:))["id"]
  end

  around do |example|
    with_timekeeping_env(Timekeeping::UserToken::PRIVATE_KEY_ENV => timekeeping_key_pair.to_pem) { example.run }
  end

  it "prepare then commit through the client reserves the entry as committed on the fake with one operation" do
    request = Invoices::ReservationRequest.new(
      company_id:, invoice_id: 501, operation_id: SecureRandom.uuid, generation: fake.generation,
      disposition: "active", entries: [entry_id]
    )

    prepared = client.prepare(request)
    expect(prepared).to be_a(Invoices::ReservationOutcome)
    expect(prepared.state).to eq("prepared")
    expect(fake.entry_locked?(entry_id)).to be(true)

    # "`commit` posts commit, then replays prepare and answers the replayed state."
    committed = client.commit(request)
    expect(committed.state).to eq("committed")
    expect(fake.reservations_for(entry_id)).to eq([{ "invoice_id" => 501, "state" => "committed" }])

    paths = fake.requests.pluck(:path)
    expect(paths).to all(start_with("/v1/companies/#{company_id}/reservations/"))
    prepare_bodies = fake.requests.filter_map { |logged| logged[:body] if logged[:path].end_with?("/reservations/prepare") }
    expect(prepare_bodies.pluck("operation_id").uniq).to eq([request.operation_id])
    expect(prepare_bodies.uniq.size).to eq(1)
  end
end

RSpec.describe Timekeeping::ReservationClient, "conflict mapping" do
  let(:fake) { TimekeepingContract::FakeTimekeeping.new(token_public_key: timekeeping_key_pair.public_key) }
  let(:client) { described_class.new(http: TimekeepingContract::FakeClient.new(timekeeping: fake, relay: nil)) }
  let(:company_id) { fake.add_company }
  let(:entry_id) do
    user_id = fake.add_user(company_id:, role: "admin")
    fake.add_entry(company_id:, user_id:, project_id: fake.add_project(company_id:))["id"]
  end

  around do |example|
    with_timekeeping_env(Timekeeping::UserToken::PRIVATE_KEY_ENV => timekeeping_key_pair.to_pem) { example.run }
  end

  it "a 409 conflict on prepare maps to refused with the fake's conflict reason" do
    fake.add_reservation(entry_id:, invoice_id: 900, state: "committed", disposition: "active")
    request = Invoices::ReservationRequest.new(
      company_id:, invoice_id: 501, operation_id: SecureRandom.uuid, generation: fake.generation,
      disposition: "active", entries: [entry_id]
    )

    outcome = client.prepare(request)

    # "a 409 `conflict` maps to refused with conflicts"
    expect(outcome.state).to eq("refused")
    expect(outcome.conflicts).to eq([{ entry_id:, reason: "on_another_invoice" }])
    expect(fake.reservations_for(entry_id)).to eq([{ "invoice_id" => 900, "state" => "committed" }])
  end
end

RSpec.describe Timekeeping::ReservationClient, "retryable 409 mapping" do
  let(:fake) { TimekeepingContract::FakeTimekeeping.new(token_public_key: timekeeping_key_pair.public_key) }
  let(:client) { described_class.new(http: TimekeepingContract::FakeClient.new(timekeeping: fake, relay: nil)) }
  let(:company_id) { fake.add_company }
  let(:entry_id) do
    user_id = fake.add_user(company_id:, role: "admin")
    fake.add_entry(company_id:, user_id:, project_id: fake.add_project(company_id:))["id"]
  end

  around do |example|
    with_timekeeping_env(Timekeeping::UserToken::PRIVATE_KEY_ENV => timekeeping_key_pair.to_pem) { example.run }
  end

  it "unresolved_operation and stale_generation answers map to retryable with that reason" do
    build = lambda do |generation: fake.generation|
      Invoices::ReservationRequest.new(
        company_id:, invoice_id: 501, operation_id: SecureRandom.uuid, generation:,
        disposition: "active", entries: [entry_id]
      )
    end
    expect(client.prepare(build.call).state).to eq("prepared")

    # "`unresolved_operation` and `stale_generation` map to retryable"
    unresolved = client.prepare(build.call)
    expect(unresolved.state).to eq("retryable")
    expect(unresolved.reason).to eq("unresolved_operation")

    stale = client.prepare(build.call(generation: fake.generation - 1))
    expect(stale.state).to eq("retryable")
    expect(stale.reason).to eq("stale_generation")
  end
end

RSpec.describe Timekeeping::ReservationClient, "mark_billed" do
  let(:fake) { TimekeepingContract::FakeTimekeeping.new(token_public_key: timekeeping_key_pair.public_key) }
  let(:client) { described_class.new(http: TimekeepingContract::FakeClient.new(timekeeping: fake, relay: nil)) }
  let(:company_id) { fake.add_company }
  let(:entry_id) do
    user_id = fake.add_user(company_id:, role: "admin")
    fake.add_entry(company_id:, user_id:, project_id: fake.add_project(company_id:))["id"]
  end

  around do |example|
    with_timekeeping_env(Timekeeping::UserToken::PRIVATE_KEY_ENV => timekeeping_key_pair.to_pem) { example.run }
  end

  it "mark_billed with an integer billed answer is committed with the billed count, and a 409 conflict is refused" do
    build = lambda do
      Invoices::ReservationRequest.new(
        company_id:, invoice_id: 501, operation_id: SecureRandom.uuid, generation: fake.generation,
        disposition: "active", entries: [entry_id]
      )
    end
    reserved = build.call
    expect(client.prepare(reserved).state).to eq("prepared")
    expect(client.commit(reserved).state).to eq("committed")

    # "A 200 mark_billed answer with an integer `billed` maps to `committed` with `counts: { billed: }`."
    billed = client.mark_billed(build.call)
    expect(billed.state).to eq("committed")
    expect(billed.counts).to eq({ billed: 1 })
    expect(fake.requests.last[:path]).to eq("/v1/companies/#{company_id}/invoices/501/mark-billed")
    expect(fake.stored_entry(entry_id)["bill_status"]).to eq("billed")

    # "A 409 `conflict` maps to refused, with `[{entry_id:, reason:}]`." holds for billing too.
    billing_conflict = lambda do |_method, _path, headers:, body: nil|
      TimekeepingContract::Response.new(status: 409, body: {
                                          "reason" => "conflict",
                                          "conflicts" => [{ "entry_id" => entry_id, "reason" => "on_another_invoice" }]
                                        })
    end
    refused = described_class.new(http: billing_conflict).mark_billed(build.call)
    expect(refused.state).to eq("refused")
    expect(refused.conflicts).to eq([{ entry_id:, reason: "on_another_invoice" }])
  end
end

RSpec.describe Timekeeping::ReservationClient, "admit" do
  it "admit answers from the local claim check and sends no request to the service" do
    sent = []
    http = lambda do |method, path, headers:, body: nil|
      sent << [method, path]
      TimekeepingContract::Response.new(status: 500, body: {})
    end
    company = create(:company)
    request = Invoices::ReservationRequest.new(
      company_id: company.id, invoice_id: 501, operation_id: SecureRandom.uuid, generation: 1,
      disposition: "active", entries: []
    )

    # "The client delegates it to `Invoices::LegacyReservations#admit`, a local claim check over `Invoices::EntryClaims` that writes nothing and sends no request."
    outcome = described_class.new(http:, credential: ->(company_id:, operation:) { "unused" }).admit(request)

    expect(outcome.state).to eq("prepared")
    expect(sent).to eq([])
  end
end

RSpec.describe Timekeeping::ReservationClient, "admit beside a draft's claim check", committed_data: true do
  it "admit answers retryable claim_lock_busy without waiting while a draft's claim check holds the claim lock, and refuses on_another_invoice once the draft commits its claim" do
    company = create(:company)
    invoice_client = create(:client, company:)
    user = create(:user, current_workspace_id: company.id)
    project = create(:project, client: invoice_client, billable: true)
    entry = create(:timesheet_entry, user:, project:, bill_status: "unbilled")
    draft = create(:invoice, company:, client: invoice_client)
    sent = create(:invoice, company:, client: invoice_client, status: :sent)
    InvoiceEntryHolding.where(company_id: company.id, invoice_id: [draft.id, sent.id]).delete_all
    request_for = lambda do |invoice|
      Invoices::ReservationRequest.new(
        company_id: company.id, invoice_id: invoice.id, operation_id: SecureRandom.uuid,
        generation: TimekeepingOwnership.current.generation, disposition: "active", entries: [entry.id]
      )
    end
    unused_http = ->(*, **) { raise "admit must send no request" }
    client = described_class.new(http: unused_http, credential: ->(**) { "unused" })
    draft_checked = Queue.new
    release_draft = Queue.new

    # The draft's save: it writes its claim, runs the claim check (which takes
    # the entry's claim lock), and holds its transaction open until released.
    draft_thread = committed_data_thread do
      ApplicationRecord.transaction do
        InvoiceEntryHolding.create!(company_id: company.id, invoice_id: draft.id, entry_ids: [entry.id],
                                    disposition: "active")
        draft_checked << Invoices::OtherInvoiceClaimCheck.new.conflicts(request_for.call(draft))
        raise "the draft was never released" if release_draft.pop(timeout: 30).nil?
      end
    end
    expect(draft_checked.pop(timeout: 30)).to eq([])

    busy_admit_thread = committed_data_thread { client.admit(request_for.call(sent)) }

    begin
      # The admit ends while the draft's transaction is still open, so it
      # never waited for the draft's claim lock.
      expect(busy_admit_thread.join(10)).to be_truthy
      busy = busy_admit_thread.value
      expect([busy.state, busy.reason]).to eq(%w[retryable claim_lock_busy])
    ensure
      release_draft << true
    end
    draft_thread.join(30)

    # Once the draft has committed its claim, the lock is free and the claim
    # is read, so the sent invoice is refused.
    refusing_admit_thread = committed_data_thread { client.admit(request_for.call(sent)) }
    outcome = refusing_admit_thread.join(30) && refusing_admit_thread.value

    expect(outcome.state).to eq("refused")
    expect(outcome.conflicts).to eq([{ entry_id: entry.id, reason: "on_another_invoice" }])
  ensure
    stop_committed_data_threads(draft_thread, busy_admit_thread, refusing_admit_thread)
  end
end

RSpec.describe Timekeeping::ReservationClient, "an abort request that fails after a reserving replay" do
  around do |example|
    with_timekeeping_env(Timekeeping::UserToken::PRIVATE_KEY_ENV => timekeeping_key_pair.to_pem) { example.run }
  end

  # "`abort` replays prepare, posts abort, replays prepare again and answers that state."
  # "A 5xx, a `ReservationHttp::Error` or an unparseable body maps to retryable."
  it "an abort whose abort request answers 503 after its replay reserved the entry is retryable, not aborted" do
    fake = TimekeepingContract::FakeTimekeeping.new(token_public_key: timekeeping_key_pair.public_key)
    company_id = fake.add_company
    user_id = fake.add_user(company_id:, role: "admin")
    project_id = fake.add_project(company_id:)
    entry_id = fake.add_entry(company_id:, user_id:, project_id:).fetch("id")
    healthy = TimekeepingContract::FakeClient.new(timekeeping: fake, relay: nil)
    abort_unavailable = Object.new
    abort_unavailable.define_singleton_method(:call) do |method, path, headers: {}, body: nil|
      if path.end_with?("/reservations/abort")
        TimekeepingContract::Response.new(status: 503, body: { "reason" => "unavailable" })
      else
        healthy.call(method, path, headers:, body:)
      end
    end
    request = Invoices::ReservationRequest.new(
      company_id:, invoice_id: 701, operation_id: SecureRandom.uuid,
      generation: fake.generation, disposition: "active", entries: [entry_id]
    )

    # The first replay itself reserves the entry, because the original prepare never arrived.
    failed = described_class.new(http: abort_unavailable).abort(request)

    expect(failed.state).to eq("retryable")
    expect(fake.entry_locked?(entry_id)).to be(true)

    # The outbox retries the row; the retried abort drops the reservation the replay made.
    expect(described_class.new(http: healthy).abort(request).state).to eq("aborted")
    expect(fake.entry_locked?(entry_id)).to be(false)
    expect(fake.reservations_for(entry_id)).to eq([])
  end
end

RSpec.describe Timekeeping::ReservationClient, "an abort whose final replay is refused" do
  # "A replay refused with 409 conflict stores nothing in the service, so a delayed copy could still reserve later."
  # The first replay and the abort both succeed here, so only the final replay's refusal keeps the abort retryable.
  it "an abort whose first replay is prepared and whose final replay gets a 409 conflict is retryable with reason conflict" do
    answers = {
      "/reservations/prepare" => [
        [200, { "operation_id" => "op", "state" => "prepared" }],
        [409, { "reason" => "conflict", "conflicts" => [{ "entry_id" => 7, "reason" => "on_another_invoice" }] }]
      ],
      "/reservations/abort" => [[200, {}]]
    }
    sent = []
    http = lambda do |_method, path, headers:, body: nil|
      route = answers.keys.find { |suffix| path.end_with?(suffix) }
      sent << route
      status, answer_body = answers.fetch(route).shift
      TimekeepingContract::Response.new(status:, body: answer_body)
    end
    request = Invoices::ReservationRequest.new(company_id: 41, invoice_id: 902, operation_id: SecureRandom.uuid,
                                               generation: 1, disposition: "active", entries: [7])

    outcome = described_class.new(http:, credential: ->(company_id:, operation:) { "unused" }).abort(request)

    expect(sent).to eq(%w[/reservations/prepare /reservations/abort /reservations/prepare])
    expect(outcome.state).to eq("retryable")
    expect(outcome.reason).to eq("conflict")
  end
end

RSpec.describe Timekeeping::ReservationClient, "an abort of an operation whose prepare answer failed the company check" do
  it "aborts once the abort is accepted, although every replay lists an entry under another company" do
    mismatched = { "operation_id" => "op", "state" => "prepared",
                   "entries" => [{ "entry_id" => 7, "company_id" => 99 }] }
    aborted = mismatched.merge("state" => "aborted")
    answers = {
      "/reservations/prepare" => [[200, mismatched], [200, mismatched], [200, aborted]],
      "/reservations/abort" => [[200, {}]]
    }
    http = lambda do |_method, path, headers:, body: nil|
      route = answers.keys.find { |suffix| path.end_with?(suffix) }
      status, answer_body = answers.fetch(route).shift
      TimekeepingContract::Response.new(status:, body: answer_body)
    end
    client = described_class.new(http:, credential: ->(company_id:, operation:) { "unused" })
    request = Invoices::ReservationRequest.new(company_id: 41, invoice_id: 903, operation_id: SecureRandom.uuid,
                                               generation: 1, disposition: "active", entries: [7])

    # The save's own prepare is refused by the company check, so the save rolls back and aborts.
    expect(client.prepare(request).state).to eq("refused")
    expect(client.abort(request).state).to eq("aborted")
  end
end

RSpec.describe Timekeeping::ReservationClient, "a commit for an unknown operation" do
  around do |example|
    with_timekeeping_env(Timekeeping::UserToken::PRIVATE_KEY_ENV => timekeeping_key_pair.to_pem) { example.run }
  end

  # "`commit` posts commit, then replays prepare and answers the replayed state. A 404 on commit maps to retryable."
  it "a commit for an operation the service never stored answers retryable and reserves nothing" do
    fake = TimekeepingContract::FakeTimekeeping.new(token_public_key: timekeeping_key_pair.public_key)
    company_id = fake.add_company
    user_id = fake.add_user(company_id:, role: "admin")
    project_id = fake.add_project(company_id:)
    entry_id = fake.add_entry(company_id:, user_id:, project_id:).fetch("id")
    client = described_class.new(http: TimekeepingContract::FakeClient.new(timekeeping: fake, relay: nil))
    request = Invoices::ReservationRequest.new(
      company_id:, invoice_id: 801, operation_id: SecureRandom.uuid,
      generation: fake.generation, disposition: "active", entries: [entry_id]
    )

    outcome = client.commit(request)

    expect(outcome.state).to eq("retryable")
    # A replay after the 404 would store a new prepared operation and reserve the entry.
    expect(fake.requests.count { |sent| sent[:path].end_with?("/reservations/prepare") }).to eq(0)
    expect(fake.entry_locked?(entry_id)).to be(false)
    expect(fake.reservations_for(entry_id)).to eq([])
  end
end

# One table per route of every answer the service can give outside the
# contract's mapping table, beside the well-formed answer that must still map.
RSpec.describe Timekeeping::ReservationClient, "answers outside the mapping table" do
  operation_id = "6f1d2c3b-4a5e-4f60-8b7a-9c0d1e2f3a4b"

  # The default credential mints a real token, so the key must be loadable or
  # every row would be retryable for the wrong reason.
  around do |example|
    with_timekeeping_env(Timekeeping::UserToken::PRIVATE_KEY_ENV => timekeeping_key_pair.to_pem) { example.run }
  end

  # answer is a [status, body] pair the service sends back, or an exception
  # the transport raises in place of an answer.
  def client_answering(answer)
    http = Object.new
    http.define_singleton_method(:call) do |_method, _path, headers: {}, body: nil|
      raise answer if answer.is_a?(Exception)

      TimekeepingContract::Response.new(status: answer[0], body: answer[1])
    end
    described_class.new(http:)
  end

  def table_request(operation_id)
    Invoices::ReservationRequest.new(company_id: 41, invoice_id: 901, operation_id:,
                                     generation: 1, disposition: "active", entries: [7])
  end

  # "Nothing outside this table maps to success."
  # "A 401, 403 or 404, an unknown status, or a missing or unknown state maps to retryable."
  # "A 5xx, a `ReservationHttp::Error` or an unparseable body maps to retryable."
  describe "prepare" do
    {
      "a 200 with the unknown state reserved_everything" => [200, { "operation_id" => operation_id, "state" => "reserved_everything" }],
      "a 200 with the unknown state reserved" => [200, { "operation_id" => operation_id, "state" => "reserved" }],
      "a 200 with the unknown state done" => [200, { "operation_id" => operation_id, "state" => "done" }],
      "a 200 with no state" => [200, { "operation_id" => operation_id }],
      "a 200 with entries but no state" => [200, { "operation_id" => operation_id, "entries" => [] }],
      "a 200 whose body is not a JSON object" => [200, "not a json object"],
      "a 200 with no body" => [200, nil],
      "a 401" => [401, { "reason" => "unauthorized" }],
      "a 403" => [403, { "reason" => "forbidden" }],
      "a 404" => [404, { "reason" => "not_found" }],
      "an unknown status carrying a known state" => [418, { "state" => "prepared",
                                                             "entries" => [{ "entry_id" => 7, "company_id" => 41 }] }],
      "an unknown status with an empty body" => [418, {}],
      "a 503 carrying a known state" => [503, { "state" => "prepared",
                                                 "entries" => [{ "entry_id" => 7, "company_id" => 41 }] }],
      "a 503" => [503, { "reason" => "unavailable" }],
      "a 409 conflict with an empty conflicts list" => [409, { "reason" => "conflict", "conflicts" => [] }],
      "a 409 conflict whose item has no entry_id" => [409, { "reason" => "conflict",
                                                              "conflicts" => [{ "reason" => "on_another_invoice" }] }],
      "a 409 conflict with no conflicts key" => [409, { "reason" => "conflict" }],
      "a transport error" => Timekeeping::ReservationHttp::Error.new("prepare failed: Timeout::Error")
    }.each do |answer_name, answer|
      it "#{answer_name} is retryable, never a success" do
        outcome = client_answering(answer).prepare(table_request(operation_id))

        expect(outcome.state).to eq("retryable")
        expect(outcome.reason).to be_nil
        expect(outcome.conflicts).to eq([])
      end
    end

    it "a 200 carrying the same known state and entries is prepared, so the status alone makes the probes above retryable" do
      answer = [200, { "state" => "prepared", "entries" => [{ "entry_id" => 7, "company_id" => 41 }] }]

      expect(client_answering(answer).prepare(table_request(operation_id)).state).to eq("prepared")
    end

    it "a 200 listing a requested entry under both the request's company and another is refused for that entry" do
      answer = [200, { "state" => "prepared", "entries" => [{ "entry_id" => 7, "company_id" => 41 },
                                                            { "entry_id" => 7, "company_id" => 42 }] }]

      outcome = client_answering(answer).prepare(table_request(operation_id))

      expect(outcome.state).to eq("refused")
      expect(outcome.conflicts).to eq([{ entry_id: 7, reason: "not_found" }])
    end

    it "a 200 listing every requested entry plus an unrequested one under the request's company is refused for the extra" do
      answer = [200, { "state" => "prepared", "entries" => [{ "entry_id" => 7, "company_id" => 41 },
                                                            { "entry_id" => 8, "company_id" => 41 }] }]

      outcome = client_answering(answer).prepare(table_request(operation_id))

      expect(outcome.state).to eq("refused")
      expect(outcome.conflicts).to eq([{ entry_id: 8, reason: "not_found" }])
    end

    # The well-formed row still maps as stated, so the rows above are not retryable only by default.
    # "A 409 `conflict` maps to refused, with `[{entry_id:, reason:}]`."
    it "a well-formed 409 conflict is refused with its conflicts" do
      answer = [409, { "reason" => "conflict", "conflicts" => [{ "entry_id" => 7, "reason" => "on_another_invoice" }] }]

      outcome = client_answering(answer).prepare(table_request(operation_id))

      expect(outcome.state).to eq("refused")
      expect(outcome.conflicts).to eq([{ entry_id: 7, reason: "on_another_invoice" }])
    end
  end

  # "A 200 mark_billed answer with an integer `billed` maps to `committed` with `counts: { billed: }`."
  # "Nothing outside this table maps to success."
  describe "mark_billed" do
    {
      "a 200 with the string billed count 3" => [200, { "billed" => "3" }],
      "a 200 with the string billed count 1" => [200, { "billed" => "1" }],
      "a 200 with no billed count" => [200, {}],
      "a 200 with a null billed count" => [200, { "billed" => nil }],
      "a 503 with an integer billed count" => [503, { "billed" => 3 }]
    }.each do |answer_name, answer|
      it "#{answer_name} is retryable, not committed" do
        outcome = client_answering(answer).mark_billed(table_request(operation_id))

        expect(outcome.state).to eq("retryable")
        expect(outcome.reason).to be_nil
        expect(outcome.counts).to eq({})
      end
    end

    # The well-formed row still maps as stated, so the rows above are not retryable only by default.
    it "a 200 with an integer billed count is committed with that count" do
      outcome = client_answering([200, { "billed" => 1 }]).mark_billed(table_request(operation_id))

      expect(outcome.state).to eq("committed")
      expect(outcome.counts).to eq({ billed: 1 })
    end
  end
end
