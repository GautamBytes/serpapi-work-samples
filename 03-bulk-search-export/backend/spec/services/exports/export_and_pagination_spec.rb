# frozen_string_literal: true

require "csv"
require "json"
require "rails_helper"

RSpec.describe "Exports and Cursor Pagination" do
  let(:simulator) do
    SerpApi::Simulator.new(
      pre_id_disconnect_rows: ["row_review"],
      stuck_processing_rows: ["row_stuck"],
      hard_fail_rows: ["row_failed"]
    )
  end

  let(:batch) do
    rows = [
      { caller_row_id: "row_google", engine: "google", q: "best ramen", location: "Austin, Texas" },
      { caller_row_id: "row_maps", engine: "google_maps", q: "coffee roaster", location: "Seattle, Washington" },
      { caller_row_id: "row_shop", engine: "google_shopping", q: "espresso grinder", location: "Austin, Texas" },
      { caller_row_id: "row_review", engine: "google", q: "plumbing", location: "Denver, Colorado" },
      { caller_row_id: "row_stuck", engine: "google", q: "dentist", location: "Chicago, Illinois" },
      { caller_row_id: "row_failed", engine: "google", q: "obscure query", location: "Austin, Texas" }
    ]

    b = Batches::Creator.new(client: simulator).call(
      name: "Multi-engine export batch",
      rows: rows,
      sla_processing_seconds: 10
    ).batch

    current_time = Time.current
    clock = -> { current_time }
    Batches::Dispatcher.new(batch: b, client: simulator, max_poll_rounds: 2, clock: clock).run!
    current_time += 30
    Batches::Dispatcher.new(batch: b.reload, client: simulator, max_poll_rounds: 2, clock: clock).run!
    b.reload
  end

  it "streams heterogeneous multi-engine CSV while retaining every caller_row_id including unresolved and failed rows" do
    streamer = Exports::Streamer.new(scope: batch.batch_rows, format: "csv")
    csv_text = streamer.each_chunk.to_a.join
    parsed = CSV.parse(csv_text, headers: true)

    row_ids = parsed.map { |r| r["caller_row_id"] }.uniq
    expect(row_ids).to match_array(%w[row_google row_maps row_shop row_review row_stuck row_failed])

    expect(parsed.find { |r| r["caller_row_id"] == "row_google" }["item_type"]).to eq("organic_result")
    expect(parsed.find { |r| r["caller_row_id"] == "row_maps" }["item_address"]).to include("Seattle")
    expect(parsed.find { |r| r["caller_row_id"] == "row_shop" }["item_price"]).to eq("$149.99")

    review_csv_row = parsed.find { |r| r["caller_row_id"] == "row_review" }
    expect(review_csv_row["row_status"]).to eq("needs_review")
    expect(review_csv_row["error_code"]).to eq("ambiguous_submission_timeout")

    stuck_csv_row = parsed.find { |r| r["caller_row_id"] == "row_stuck" }
    expect(stuck_csv_row["row_status"]).to eq("stuck_sla")
    expect(stuck_csv_row["serpapi_search_id"]).to be_present
  end

  it "streams valid NDJSON/JSONL with one JSON object per row" do
    streamer = Exports::Streamer.new(scope: batch.batch_rows, format: "jsonl")
    lines = streamer.each_chunk.to_a.join.lines
    expect(lines.size).to eq(6)

    parsed_rows = lines.map { |line| JSON.parse(line) }
    expect(parsed_rows.map { |r| r["caller_row_id"] }).to match_array(%w[row_google row_maps row_shop row_review row_stuck row_failed])
    expect(parsed_rows.find { |r| r["caller_row_id"] == "row_shop" }.dig("result", "shopping_results")).to be_an(Array)
  end

  it "paginates deterministically with opaque keyset cursors (#65) and filters by engine/location/status (#125)" do
    all_seen = []
    cursor = nil
    loop do
      page = Exports::CursorPaginator.new(scope: batch.batch_rows).paginate(cursor: cursor, limit: 2)
      all_seen.concat(page.items.map(&:caller_row_id))
      break unless page.has_more

      cursor = page.next_cursor
    end

    expect(all_seen).to eq(%w[row_google row_maps row_shop row_review row_stuck row_failed])

    austin_succeeded = Exports::CursorPaginator.new(
      scope: batch.batch_rows,
      filters: { location: "austin", status: "succeeded" }
    ).paginate(limit: 10)
    expect(austin_succeeded.items.map(&:caller_row_id)).to eq(%w[row_google row_shop])
  end

  it "neutralizes spreadsheet formula injection in CSV exports while keeping JSONL values raw" do
    sim = SerpApi::Simulator.new
    formula_batch = Batches::Creator.new(client: sim).call(
      name: "Formula safety batch",
      rows: [
        { caller_row_id: "=row_1", engine: "google", q: "+1+1", location: "@SUM(A1:A2)" },
        { caller_row_id: "row_2", engine: "google", q: "-2+3", location: "Austin" }
      ]
    ).batch

    row1 = formula_batch.batch_rows.find_by!(caller_row_id: "=row_1")
    row1.update!(
      status: "succeeded",
      result_json: {
        "organic_results" => [
          {
            "position" => 1,
            "title" => '=HYPERLINK("https://evil.example","Click")',
            "link" => "https://example.com/safe",
            "source" => "\t=CMD|' /C calc'!A0",
            "snippet" => "  +malicious()"
          }
        ]
      }.to_json
    )

    csv_text = Exports::Streamer.new(scope: formula_batch.batch_rows, format: "csv").each_chunk.to_a.join
    parsed_csv = CSV.parse(csv_text, headers: true)
    first = parsed_csv.first

    expect(first["caller_row_id"]).to eq("'=row_1")
    expect(first["query"]).to eq("'+1+1")
    expect(first["location"]).to eq("'@SUM(A1:A2)")
    expect(first["item_title"]).to eq(%('=HYPERLINK("https://evil.example","Click")))
    expect(first["item_source"]).to eq("'\t=CMD|' /C calc'!A0")
    expect(first["item_snippet"]).to eq("'  +malicious()")
    expect(first["item_position"]).to eq("1")

    # JSONL retains unprefixed canonical JSON strings
    jsonl_first = JSON.parse(Exports::Streamer.new(scope: formula_batch.batch_rows, format: "jsonl").each_chunk.to_a.join.lines.first)
    expect(jsonl_first["caller_row_id"]).to eq("=row_1")
    expect(jsonl_first.dig("result", "organic_results", 0, "title")).to eq('=HYPERLINK("https://evil.example","Click")')
  end
end
