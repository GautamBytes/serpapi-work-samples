# frozen_string_literal: true

require "rails_helper"

RSpec.describe Parsers::GoogleKgMenuParser do
  let(:fixtures_dir) { File.expand_path("../../../fixtures/kg_menus", __dir__) }

  it "parses a single structured KG menu into #1771 categories schema" do
    html = File.read(File.join(fixtures_dir, "01_single_menu.html"))
    parsed = described_class.new(html).parse

    expect(parsed["google_place_id"]).to eq("ChIJ56aP6JVZwokR5z7-kL9w9vE")
    expect(parsed["menu_status"]).to eq("single_menu")
    expect(parsed["categories"].map { |c| c["name"] }).to eq(%w[Antipasti Pasta])

    tonnarelli = parsed["categories"][1]["items"].first
    expect(tonnarelli).to eq(
      "name" => "Tonnarelli",
      "price" => 27.0,
      "price_text" => "$27",
      "description" => "Cacio e pepe"
    )
  end

  it "parses multiple structured KG menus (Lunch & Dinner) without collapsing same-name dishes" do
    html = File.read(File.join(fixtures_dir, "02_multiple_menus.html"))
    parsed = described_class.new(html).parse

    expect(parsed["menu_status"]).to eq("multiple_menus")
    expect(parsed["menus"].map { |m| m["name"] }).to eq(%w[Lunch Dinner])

    lunch_burger = parsed["menus"][0]["categories"][0]["items"].first
    dinner_burger = parsed["menus"][1]["categories"][0]["items"].first
    expect(lunch_burger["name"]).to eq("Dry-Aged Burger")
    expect(lunch_burger["price"]).to eq(19.5)
    expect(dinner_burger["name"]).to eq("Dry-Aged Burger")
    expect(dinner_burger["price"]).to eq(26.0)
  end

  it "detects highlights_only KG state to trigger Layer B multi-source fallback" do
    html = File.read(File.join(fixtures_dir, "03_menu_highlights.html"))
    parsed = described_class.new(html).parse

    expect(parsed["menu_status"]).to eq("highlights_only")
    expect(parsed["menus"]).to eq([])
    expect(parsed["highlights"].map { |h| h["name"] }).to eq(["Butcher's Feast", "Steak Omakase"])
  end

  it "returns clean no_data when no KG menu block exists" do
    html = File.read(File.join(fixtures_dir, "04_no_menu.html"))
    parsed = described_class.new(html).parse

    expect(parsed["menu_status"]).to eq("no_data")
    expect(parsed["menus"]).to eq([])
    expect(parsed["highlights"]).to eq([])
  end
end
