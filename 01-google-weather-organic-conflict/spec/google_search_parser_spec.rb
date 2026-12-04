# frozen_string_literal: true

RSpec.describe GoogleSearchParser do
  def fixture(name)
    File.read(File.expand_path("../fixtures/#{name}", __dir__))
  end

  let(:result) { described_class.new(fixture("weather_austin_desktop_2025_03_14.html")).parse }

  it "returns an answer_box hash" do
    expect(result[:answer_box]).to be_a(Hash)
  end

  describe "answer_box" do
    let(:answer_box) { result[:answer_box] }

    it "has proper weather result type" do
      expect(answer_box[:type]).to eq(:weather_result)
    end

    {
      temperature: String,
      unit: String,
      precipitation: String,
      humidity: String,
      wind: String,
      location: String,
      weather: String,
      date: String
    }.each do |attribute, type|
      it "has #{attribute}" do
        expect(answer_box[attribute]).to be_a(type)
        expect(answer_box[attribute]).not_to be_empty if answer_box[attribute].respond_to?(:empty?)
      end
    end
  end

  it "returns organic_results array" do
    expect(result[:organic_results]).to be_an(Array)
    expect(result[:organic_results]).not_to be_empty
  end

  describe "organic_results" do
    let(:organic_results) { result[:organic_results] }

    {
      position: Integer,
      title: String,
    }.each do |attribute, type|
      it "has #{attribute}" do
        organic_results.each do |organic_result|
          expect(organic_result[attribute]).to be_a(type)
          expect(organic_result[attribute]).not_to be_empty if organic_result[attribute].respond_to?(:empty?)
        end
      end
    end

    it "excludes Weather, People also ask, Twitter Results, and Top stories sections" do
      titles = organic_results.map { |entry| entry[:title] }

      expect(titles).not_to include("Weather Result")
      expect(titles).not_to include("People also ask")
      expect(titles).not_to include("Twitter Results")
      expect(titles).not_to include("Top stories")
      expect(organic_results.map { |entry| entry[:link] }).to all(start_with("http"))
    end

    it "assigns strictly sequential positions after filtering non-organic and empty blocks" do
      expect(organic_results.size).to eq(8)
      expect(organic_results.map { |entry| entry[:position] }).to eq((1..8).to_a)
    end

    it "preserves all legitimate Austin weather organic results in order" do
      expect(organic_results.map { |entry| [entry[:position], entry[:source], entry[:title]] }).to eq([
        [1, "The Weather Channel", "10-Day Weather Forecast for Austin, TX"],
        [2, "AccuWeather", "Austin, TX Weather Forecast"],
        [3, "The Weather Channel", "10-Day Weather Forecast for West Lake Hills, TX"],
        [4, "KXAN Austin", "Fire danger jumps Friday as cold front arrives"],
        [5, "KVUE", "Austin Weather | Austin, Texas"],
        [6, "The Weather Channel", "Austin, TX Forecast"],
        [7, "The Weather Channel", "10-Day Weather Forecast for Austin, TX"],
        [8, "Weather Underground", "Austin, TX 10-Day Weather Forecast"]
      ])
    end
  end

  describe "structural exclusion and layout resilience" do
    it "excludes non-organic SERP modules structurally even under non-English localized headings" do
      html = <<~HTML
        <div id="rso">
          <div class="MjjYud">
            <div class="obcontainer">
              <h2 class="bNg8Rb">Wetterergebnis</h2>
              <div id="wob_wc"><a href="#"><h3>Wetter Berlin</h3></a></div>
            </div>
          </div>
          <div class="MjjYud"></div>
          <div class="MjjYud">
            <div class="g tF2Cxc">
              <div class="yuRUbf">
                <a href="https://example.de/icon" aria-hidden="true"><img src="icon.png"></a>
                <a href="https://www.wetter.de/berlin"><h3>Wetter Berlin 7 Tage</h3></a>
              </div>
              <div class="VuuXrf">Wetter.de</div>
              <div class="VwiC3b">Aktuelles Wetter in Berlin.</div>
            </div>
          </div>
          <div class="MjjYud">
            <div class="cUnQKe">
              <div role="heading">Ähnliche Fragen</div>
              <g-accordion-expander>
                <div class="yuRUbf"><a href="https://example.de/paa"><h3>Embedded PAA Result</h3></a></div>
              </g-accordion-expander>
            </div>
          </div>
          <div class="MjjYud">
            <h2 class="bNg8Rb">Beiträge auf X</h2>
            <g-section-with-header>
              <g-scrolling-carousel>
                <a href="https://x.com/weather/status/123"><h3>Tweet Card</h3></a>
              </g-scrolling-carousel>
            </g-section-with-header>
          </div>
          <div class="MjjYud">
            <g-section-with-header>
              <div role="heading">Schlagzeilen</div>
              <a href="https://news.example.de/storm"><h3>Top Story Card</h3></a>
            </g-section-with-header>
          </div>
          <div class="MjjYud">
            <div class="g tF2Cxc">
              <h3><a href="/url?q=https%3A%2F%2Fwww.dwd.de%2Fberlin&amp;sa=U">Deutscher Wetterdienst Berlin</a></h3>
              <div class="VuuXrf">DWD</div>
            </div>
          </div>
        </div>
      HTML

      parsed = described_class.new(html).parse

      expect(parsed[:organic_results]).to eq([
        {
          position: 1,
          title: "Wetter Berlin 7 Tage",
          link: "https://www.wetter.de/berlin",
          source: "Wetter.de",
          snippet: "Aktuelles Wetter in Berlin."
        },
        {
          position: 2,
          title: "Deutscher Wetterdienst Berlin",
          link: "https://www.dwd.de/berlin",
          source: "DWD"
        }
      ])
    end

    it "preserves a legitimate organic result when its .MjjYud wrapper also contains a nested non-organic module" do
      html = <<~HTML
        <div id="rso">
          <div class="MjjYud">
            <div class="g tF2Cxc">
              <div class="yuRUbf">
                <a href="https://weather.gov/austin"><h3>National Weather Service — Austin</h3></a>
              </div>
              <div class="VuuXrf">National Weather Service</div>
              <div class="VwiC3b">Official forecast and advisories for Austin, TX.</div>
            </div>
            <div class="cUnQKe">
              <div role="heading">People also ask</div>
              <g-accordion-expander>
                <div class="g tF2Cxc">
                  <div class="yuRUbf">
                    <a href="https://example.com/paa-embedded"><h3>Should Not Leak From Nested PAA</h3></a>
                  </div>
                </div>
              </g-accordion-expander>
            </div>
            <g-scrolling-carousel>
              <a href="https://example.com/carousel-card"><h3>Nested Carousel Card</h3></a>
            </g-scrolling-carousel>
          </div>
          <div class="MjjYud">
            <div class="g tF2Cxc">
              <div class="yuRUbf">
                <a href="JAVASCRIPT:alert(1)"><h3>Malicious Scheme</h3></a>
              </div>
            </div>
          </div>
          <div class="MjjYud">
            <div class="g tF2Cxc">
              <div class="yuRUbf">
                <a href="https://example.com/second-valid"><h3>Second Valid Result</h3></a>
              </div>
              <div class="VuuXrf">Example Weather</div>
            </div>
          </div>
        </div>
      HTML

      parsed = described_class.new(html).parse

      expect(parsed[:organic_results]).to eq([
        {
          position: 1,
          title: "National Weather Service — Austin",
          link: "https://weather.gov/austin",
          source: "National Weather Service",
          snippet: "Official forecast and advisories for Austin, TX."
        },
        {
          position: 2,
          title: "Second Valid Result",
          link: "https://example.com/second-valid",
          source: "Example Weather"
        }
      ])
    end

    it "deduplicates a valid organic card that has a nested eligible wrapper while keeping neighboring cards and sequential ranks" do
      html = <<~HTML
        <div id="rso">
          <div class="MjjYud">
            <div class="g">
              <div class="tF2Cxc">
                <div class="yuRUbf">
                  <a href="https://weather.gov/austin-nested"><h3>Nested Wrapper Organic Result</h3></a>
                </div>
                <div class="VuuXrf">NWS Austin</div>
                <div class="VwiC3b">Forecast inside div.g > div.tF2Cxc.</div>
              </div>
            </div>
            <div class="g tF2Cxc">
              <div class="yuRUbf">
                <a href="https://example.com/neighbor-same-wrapper"><h3>Neighbor Inside Same MjjYud</h3></a>
              </div>
              <div class="VuuXrf">Neighbor Weather</div>
            </div>
          </div>
          <div class="MjjYud">
            <div class="g tF2Cxc">
              <div class="yuRUbf">
                <a href="https://example.com/next-wrapper"><h3>Third Organic Result</h3></a>
              </div>
              <div class="VuuXrf">Third Source</div>
            </div>
          </div>
        </div>
      HTML

      parsed = described_class.new(html).parse

      expect(parsed[:organic_results]).to eq([
        {
          position: 1,
          title: "Nested Wrapper Organic Result",
          link: "https://weather.gov/austin-nested",
          source: "NWS Austin",
          snippet: "Forecast inside div.g > div.tF2Cxc."
        },
        {
          position: 2,
          title: "Neighbor Inside Same MjjYud",
          link: "https://example.com/neighbor-same-wrapper",
          source: "Neighbor Weather"
        },
        {
          position: 3,
          title: "Third Organic Result",
          link: "https://example.com/next-wrapper",
          source: "Third Source"
        }
      ])
    end

    it "preserves an ancestor organic result alongside two nested wrappers for another result plus an independent neighbor" do
      html = <<~HTML
        <div id="rso">
          <div class="MjjYud">
            <div class="g">
              <div class="yuRUbf">
                <a href="https://weather.gov/austin-parent"><h3>Parent Organic Result</h3></a>
              </div>
              <div class="VuuXrf">Parent Weather Source</div>
              <div class="VwiC3b">Parent forecast summary.</div>
              <div class="g">
                <div class="tF2Cxc">
                  <div class="yuRUbf">
                    <a href="https://weather.gov/austin-child"><h3>Nested Child Organic Result</h3></a>
                  </div>
                  <div class="VuuXrf">Child Weather Source</div>
                  <div class="VwiC3b">Child forecast summary inside two nested wrappers.</div>
                </div>
              </div>
            </div>
            <div class="g tF2Cxc">
              <div class="yuRUbf">
                <a href="https://example.com/independent-neighbor"><h3>Independent Neighbor Result</h3></a>
              </div>
              <div class="VuuXrf">Neighbor Source</div>
              <div class="VwiC3b">Independent neighbor forecast.</div>
            </div>
          </div>
        </div>
      HTML

      parsed = described_class.new(html).parse

      expect(parsed[:organic_results]).to eq([
        {
          position: 1,
          title: "Parent Organic Result",
          link: "https://weather.gov/austin-parent",
          source: "Parent Weather Source",
          snippet: "Parent forecast summary."
        },
        {
          position: 2,
          title: "Nested Child Organic Result",
          link: "https://weather.gov/austin-child",
          source: "Child Weather Source",
          snippet: "Child forecast summary inside two nested wrappers."
        },
        {
          position: 3,
          title: "Independent Neighbor Result",
          link: "https://example.com/independent-neighbor",
          source: "Neighbor Source",
          snippet: "Independent neighbor forecast."
        }
      ])
    end

    it "handles pages without a weather answer box or organic results cleanly" do
      parsed = described_class.new("<html><body><div id='rso'></div></body></html>").parse

      expect(parsed[:answer_box]).to be_nil
      expect(parsed[:organic_results]).to eq([])
    end
  end
end
