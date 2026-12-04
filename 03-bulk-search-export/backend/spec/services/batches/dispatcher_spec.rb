# frozen_string_literal: true

require "rails_helper"

RSpec.describe Batches::Dispatcher do
  def build_20_rows
    keywords = ["plumber", "coffee shop", "running shoes", "emergency dentist", "best tacos"]
    cities = ["Austin, Texas", "Seattle, Washington", "Denver, Colorado", "Chicago, Illinois"]
    engines = %w[google google_maps google_shopping]

    rows = []
    idx = 0
    keywords.each do |kw|
      cities.each do |city|
        idx += 1
        rows << {
          caller_row_id: format("seo_%02d", idx),
          engine: engines[(idx - 1) % engines.size],
          q: kw,
          location: city
        }
      end
    end
    rows
  end

  it "proves zero duplicate credit burn on crash-after-ID, quarantines pre-ID disconnects, retries 429/503, and escalates #4227 stuck Processing" do
    simulator = SerpApi::Simulator.new(
      total_searches_left: 1000,
      pre_id_disconnect_rows: ["seo_12"],
      stuck_processing_rows: ["seo_16"],
      rate_limit_once_rows: ["seo_03"],
      server_503_once_rows: ["seo_04"],
      hard_fail_rows: ["seo_19"],
      polls_before_ready: 1
    )

    batch = Batches::Creator.new(client: simulator).call(
      name: "20-row multi-engine fault test",
      rows: build_20_rows,
      sla_processing_seconds: 60
    ).batch

    expect do
      described_class.new(
        batch: batch,
        client: simulator,
        crash_after_persist_row_ids: ["seo_07"],
        max_poll_rounds: 1
      ).run!
    end.to raise_error(Batches::Dispatcher::SimulatedWorkerCrash)

    row7_after_crash = batch.batch_rows.find_by!(caller_row_id: "seo_07")
    expect(row7_after_crash.status).to eq("submitted")
    expect(row7_after_crash.serpapi_search_id).to be_present
    expect(simulator.submission_count_for("seo_07")).to eq(1)

    row9 = batch.batch_rows.find_by!(caller_row_id: "seo_09")
    row9.update!(status: "dispatching", submission_attempts: 1, serpapi_search_id: nil)

    current_time = Time.current
    clock = -> { current_time }

    described_class.new(
      batch: batch.reload,
      client: simulator,
      max_poll_rounds: 2,
      clock: clock
    ).run!

    current_time += 120
    described_class.new(
      batch: batch.reload,
      client: simulator,
      max_poll_rounds: 2,
      clock: clock
    ).run!

    batch.reload
    expect(batch.status).to eq("completed_with_issues")

    row7 = batch.batch_rows.find_by!(caller_row_id: "seo_07")
    expect(row7.status).to eq("succeeded")
    expect(simulator.submission_count_for("seo_07")).to eq(1)
    expect(batch.audit_events.where(batch_row: row7, event_type: "row_crash_recovered")).to exist

    expect(row9.reload.status).to eq("needs_review")
    expect(row9.error_code).to eq("worker_crash_before_id_persisted")
    expect(simulator.submission_count_for("seo_09")).to eq(0)

    row12 = batch.batch_rows.find_by!(caller_row_id: "seo_12")
    expect(row12.status).to eq("needs_review")
    expect(row12.error_code).to eq("ambiguous_submission_timeout")
    expect(simulator.submission_count_for("seo_12")).to eq(1)

    expect(batch.batch_rows.find_by!(caller_row_id: "seo_03").status).to eq("succeeded")
    expect(batch.batch_rows.find_by!(caller_row_id: "seo_04").status).to eq("succeeded")
    expect(simulator.submission_count_for("seo_03")).to eq(1)
    expect(simulator.submission_count_for("seo_04")).to eq(1)

    row16 = batch.batch_rows.find_by!(caller_row_id: "seo_16")
    expect(row16.status).to eq("stuck_sla")
    expect(row16.serpapi_search_id).to be_present
    expect(row16.serpapi_inspect_url).to include(row16.serpapi_search_id)
    expect(simulator.submission_count_for("seo_16")).to eq(1)

    row19 = batch.batch_rows.find_by!(caller_row_id: "seo_19")
    expect(row19.status).to eq("failed")
    expect(row19.error_code).to eq("serpapi_search_error")

    expect(simulator.all_submission_counts.values).to all(eq(1))

    recovered_id = simulator.search_ids_for("seo_12").first
    Batches::OperatorActions.new(batch: batch, row: row12).resolve!(
      action: "attach_search_id",
      search_id: recovered_id,
      reason: "Verified accepted in SerpApi Dashboard"
    )
    described_class.new(batch: batch.reload, client: simulator, max_poll_rounds: 2).run!

    expect(row12.reload.status).to eq("succeeded")
    expect(simulator.submission_count_for("seo_12")).to eq(1)
  end

  it "enforces Account API preflight credit budget and batch-level idempotency_key" do
    low_credit_sim = SerpApi::Simulator.new(total_searches_left: 5)

    expect do
      Batches::Creator.new(client: low_credit_sim).call(
        name: "Too big batch",
        rows: build_20_rows
      )
    end.to raise_error(Batches::InsufficientCreditsError, /only 5 remaining/)

    ok_sim = SerpApi::Simulator.new(total_searches_left: 500)
    first = Batches::Creator.new(client: ok_sim).call(
      name: "Idempotent batch",
      rows: build_20_rows.first(3),
      idempotency_key: "client-req-abc-123"
    )
    second = Batches::Creator.new(client: ok_sim).call(
      name: "Idempotent batch retry",
      rows: build_20_rows.first(3),
      idempotency_key: "client-req-abc-123"
    )

    expect(first.created).to be(true)
    expect(second.created).to be(false)
    expect(second.batch.id).to eq(first.batch.id)
  end
end
