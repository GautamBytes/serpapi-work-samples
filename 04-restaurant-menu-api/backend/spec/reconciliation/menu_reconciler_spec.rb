# frozen_string_literal: true

require "rails_helper"

RSpec.describe Reconciliation::MenuReconciler do
  it "passes all 28 hand-labeled restaurant ground-truth benchmark cases with 0 wrong merges and 0 wrong prices" do
    report = Evaluation::BenchmarkRunner.run
    summary = report[:summary]

    expect(summary[:restaurants_evaluated]).to eq(28)
    expect(summary[:real_html_backed_cases]).to eq(1)
    expect(summary[:synthetic_fixture_cases]).to eq(27)
    expect(summary[:cases_passed]).to eq(28)
    expect(summary[:wrong_merges]).to eq(0)
    expect(summary[:wrong_prices]).to eq(0)
    expect(summary[:actual_cross_branch_rejections]).to eq(7)
    expect(summary[:cross_branch_rejection_rate_pct]).to eq(100.0)
    expect(summary[:actual_abstentions]).to eq(4)
    expect(summary[:abstention_rate_pct]).to eq(100.0)
    expect(summary[:partial_refresh_preserved_ok]).to eq(4)
    expect(summary[:partial_refresh_pass_rate_pct]).to eq(100.0)
    expect(summary[:synthetic_fixture_markup_avg_pct]).to be_between(15.0, 25.0)
  end

  it "emits both strict @coopers #1771 single/multi-menu schemas and rich provenance envelopes" do
    via_carota = Evaluation::Corpus.find_by_place_id("ChIJ56aP6JVZwokR5z7-kL9w9vE")
    reconciled = described_class.new(place: via_carota[:place], source_payloads: via_carota[:source_payloads]).reconcile
    formatted = Reconciliation::SchemaFormatter.format(reconciled)

    strict = formatted["schema_1771_compatible"]
    expect(strict["google_place_id"]).to eq("ChIJ56aP6JVZwokR5z7-kL9w9vE")
    expect(strict["menus"].map { |m| m["name"] }).to eq(["Main Menu", "Lista del Vini"])

    # Verify strict schema contains only @coopers's requested fields
    sample_item = strict["menus"].first["categories"].first["items"].first
    expect(sample_item.keys - %w[name price price_text description]).to be_empty
  end
end
