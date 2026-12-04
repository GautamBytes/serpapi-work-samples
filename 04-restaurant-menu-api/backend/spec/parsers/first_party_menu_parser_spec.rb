# frozen_string_literal: true

require "rails_helper"

RSpec.describe Parsers::FirstPartyMenuParser do
  let(:via_carota_html) { File.read(File.expand_path("../../../fixtures/via_carota_text.html", __dir__)) }

  it "parses the real live-downloaded Via Carota plain-text menu with multi-price wines, descriptions, and zero duplication" do
    parsed = described_class.parse_html(via_carota_html, source_url: "https://www.viacarota.com/text")

    expect(parsed["price_context"]).to eq("dine_in")
    expect(parsed["menus"].map { |m| m["name"] }).to eq(["Main Menu", "Lista del Vini"])

    main_cats = parsed["menus"][0]["categories"]
    expect(main_cats.map { |c| [c["name"], c["items"].size] }).to eq([
      ["Spuntini", 2],
      ["Bruschetta", 2],
      ["Antipasti", 6],
      ["Verdure", 15],
      ["Pasta", 5],
      ["Pesce", 4],
      ["Carne", 4],
      ["Specials", 2]
    ])

    pasta = main_cats.find { |c| c["name"] == "Pasta" }
    tonnarelli = pasta["items"].find { |i| i["name"] == "tonnarelli" }
    expect(tonnarelli).to include("price" => 27.0, "price_text" => "$27", "description" => "cacio pepe")

    # Verify multi-price wine variants ($19 $29 $76 -> Glass / Quartino / Bottle) and "$ 270" quirk
    bianci = parsed["menus"][1]["categories"].find { |c| c["name"] == "Bianci" }
    arneis = bianci["items"].find { |i| i["name"].include?("Langhe Arneis") }
    expect(arneis["variants"].map { |v| [v["label"], v["price"]] }).to eq([
      ["Glass", 19.0],
      ["Quartino", 29.0],
      ["Bottle", 76.0]
    ])

    pepe = bianci["items"].find { |i| i["name"].include?("Emidio Pepe") }
    expect(pepe["price"]).to eq(270.0)

    # Verify Aperitivi attaches following description paragraph instead of creating phantom dishes
    aperitivi = parsed["menus"][1]["categories"].find { |c| c["name"] == "Aperitivi" }
    expect(aperitivi["items"].size).to eq(4)
    expect(aperitivi["items"].first).to include("name" => "SBAGLIATO", "price" => 19.0, "description" => "Campari, vermouth & Prosecco")
  end

  it "parses SerpApi Extract API Markdown menus cleanly" do
    md = <<~MD
      # Menu
      ## Tacos
      - Al Pastor - spit-roasted pork, pineapple, cilantro $5.50
      - Carne Asada - grilled steak, onion, salsa verde $6.25
      ## Drinks
      - Agua Fresca $4
    MD

    parsed = described_class.parse_markdown(md, source_url: "https://tacos.example.com/menu")
    expect(parsed["menus"].map { |m| m["name"] }).to eq(["Main Menu", "Drinks"])
    expect(parsed["menus"].first["categories"].first["items"].first).to include(
      "name" => "Al Pastor",
      "price" => 5.5,
      "description" => "spit-roasted pork, pineapple, cilantro"
    )
    expect(parsed["menus"].last["categories"].first["items"].first).to include(
      "name" => "Agua Fresca",
      "price" => 4.0
    )
  end
end
