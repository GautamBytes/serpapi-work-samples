# frozen_string_literal: true

RSpec.describe GoogleAiOverviewParser do
  def fixture(name)
    File.read(File.expand_path("../fixtures/#{name}", __dir__))
  end

  let(:result) { described_class.new(fixture("google_ai_overview_top_stories_iran_war_status.html")).parse }

  it "returns an ai_overview hash" do
    expect(result[:ai_overview]).to be_a(Hash)
  end

  it "returns text_blocks array" do
    expect(result[:ai_overview][:text_blocks]).to be_an(Array)
    expect(result[:ai_overview][:text_blocks]).not_to be_empty
  end

  describe "text_blocks" do
    let(:text_blocks) { result[:ai_overview][:text_blocks] }

    {
      type: String,
      snippet: String,
    }.each do |attribute, type|
      it "has #{attribute}" do
        text_blocks.each do |text_block|
          expect(text_block[attribute]).to be_a(type)
          expect(text_block[attribute]).not_to be_empty if text_block[attribute].respond_to?(:empty?)
        end
      end
    end

    it "recovers the full first paragraph including the continuation sentence without inline citation noise" do
      lead = text_blocks.first[:snippet]

      expect(lead).to eq(
        "The United States and Iran have reached an interim memorandum of understanding to end hostilities, " \
        "though technical negotiations continue in Switzerland. While a roadmap for a final deal within 60 days " \
        "has been established, disputes remain over nuclear inspections and control of the Strait of Hormuz."
      )
      expect(lead).not_to include("Al Jazeera")
      expect(lead).not_to include("+2")
    end

    it "preserves subsequent paragraph blocks in document order" do
      expect(text_blocks.map { |block| block[:snippet] }).to include(
        "Current developments regarding the conflict with Iran include:"
      )
    end
  end

  describe "top_stories" do
    let(:top_stories) { result[:ai_overview][:top_stories] }

    it "extracts all four Top Stories cards from the AI Overview carousel" do
      expect(top_stories).to be_an(Array)
      expect(top_stories.size).to eq(4)
    end

    it "extracts required fields with clean publisher names, dates, and URLs" do
      expect(top_stories.map { |story| [story[:source], story[:date], story[:link]] }).to eq([
        [
          "CBS News",
          "6 hours ago",
          "https://www.cbsnews.com/live-updates/iran-us-war-trump-nuclear-sites-strait-of-hormuz/"
        ],
        [
          "Al Jazeera",
          "2 days ago",
          "https://www.aljazeera.com/news/liveblog/2026/6/22/iran-war-live-first-day-of-us-talks-covers-lebanon-hormuz-frozen-assets"
        ],
        [
          "WUSA9",
          "15 hours ago",
          "https://www.wusa9.com/video/news/nation-world/attack-on-iran/iran-says-it-will-never-return-to-pre-war-status/65-05a0091a-33be-404a-b24f-a122e8c219b4"
        ],
        [
          "Palestine Chronicle",
          "1 day ago",
          "https://www.palestinechronicle.com/iran-says-hormuz-will-not-return-to-pre-war-status-under-new-understanding/"
        ]
      ])
    end

    it "extracts complete titles for both article tiles and video tiles" do
      expect(top_stories.map { |story| story[:title] }).to eq([
        'Live Updates: Trump says Iran "completely agreed" to nuclear inspections, but Tehran denies any such plans',
        "Iran war updates: Trump says Iran ‘will agree’ to allow weapons inspections",
        "Iran says it will never return to pre-war status",
        "Iran Says Hormuz Will Not Return to Pre-War Status under New Understanding"
      ])
    end

    it "resolves deferred _setImagesSrc thumbnails and omits placeholder-only images" do
      cbs, al_jazeera, wusa9, palestine_chronicle = top_stories

      [cbs, al_jazeera, palestine_chronicle].each do |story|
        expect(story[:thumbnail]).to start_with("data:image/jpeg;base64,")
        expect(story[:thumbnail]).not_to include("\\x3d")
      end

      # Video card has no article thumbnail image in the fixture; must not fall back to favicon or 1x1 GIF.
      expect(wusa9).not_to have_key(:thumbnail)

      top_stories.each do |story|
        expect(story[:source_logo]).to start_with("data:image/png;base64,")
        expect(story[:source_logo]).not_to include("\\x3d")
      end
    end
  end

  describe "layout variations and defensive edge cases" do
    it "handles alternative AI Overview containers without .n6owBd using [data-subtree='aimfl,mfl'] fallback" do
      html = <<~HTML
        <div class="em0bhd EyBRub">
          <div class="niO4u">
            <div>
              <span data-subtree="aimfl,mfl">First sentence fragment</span>
              <span data-subtree="aimfl,mfl"> continues cleanly here.</span>
              <span class="WBgIic"><button data-amic="true">Reuters +1</button></span>
            </div>
          </div>
        </div>
      HTML

      parsed = described_class.new(html).parse

      expect(parsed[:ai_overview][:text_blocks]).to eq([
        { type: "paragraph", snippet: "First sentence fragment continues cleanly here." }
      ])
      expect(parsed[:ai_overview]).not_to have_key(:top_stories)
    end

    it "unwraps Google /goto and /url redirects, deduplicates cards, and drops non-navigable anchors" do
      html = <<~HTML
        <div class="EyBRub jUja0e">
          <div class="LT6XE">
            <div class="n6owBd">Summary paragraph.</div>
            <div data-sn-container>
              <div role="list">
                <div role="listitem">
                  <a href="/goto?token=abc" ping="/url?sa=t&amp;url=https%3A%2F%2Fexample.com%2Fstory-1&amp;ved=123">
                    <div class="Ewk6Rb"><img data-src="https://cdn.example.com/thumb1.jpg" src="data:image/gif;base64,R0lGODlhAQABAIAAAP///////yH5BAEKAAEALAAAAAABAAEAAAICTAEAOw=="></div>
                    <div class="UAXhpe">Story One</div>
                    <div class="ukHfG">3 hours ago</div>
                    <div class="mCDezf"><div class="qBL1zf">Example News</div></div>
                  </a>
                </div>
                <div role="listitem">
                  <a href="/url?q=https%3A%2F%2Fexample.com%2Fstory-1&amp;sa=U">
                    <div class="UAXhpe">Story One Duplicate</div>
                  </a>
                </div>
                <div role="listitem">
                  <a href="/url?q=https%3A%2F%2Fexample.com%2Fstory-2&amp;sa=U">
                    <div class="UAXhpe">Story Two</div>
                    <time>Yesterday</time>
                    <div class="mCDezf"><div class="qBL1zf">Daily Wire</div></div>
                  </a>
                </div>
                <div role="listitem">
                  <a href="#">
                    <div class="UAXhpe">Broken Anchor Card</div>
                  </a>
                </div>
              </div>
            </div>
          </div>
        </div>
      HTML

      parsed = described_class.new(html).parse
      stories = parsed[:ai_overview][:top_stories]

      expect(stories).to eq([
        {
          title: "Story One",
          link: "https://example.com/story-1",
          source: "Example News",
          date: "3 hours ago",
          thumbnail: "https://cdn.example.com/thumb1.jpg"
        },
        {
          title: "Story Two",
          link: "https://example.com/story-2",
          source: "Daily Wire",
          date: "Yesterday"
        }
      ])
    end

    it "preserves spacing cleanly when inline citation pills sit mid-paragraph and resolves singular _setImageSrc" do
      html = <<~HTML
        <div class="EyBRub jUja0e">
          <div class="LT6XE">
            <div class="n6owBd">Sentence one.<span class="WBgIic"><button data-amic="true">BBC +1</button></span>Sentence two<span class="DHPVt"><button data-amic="true">Reuters</button></span>, continued.</div>
            <div data-sn-container>
              <div role="list">
                <div role="listitem">
                  <a href="https://example.com/news">
                    <div class="Ewk6Rb"><img id="img-singular-1" class="HkNHyd" src="data:image/gif;base64,R0lGODlhAQABAIAAAP///////yH5BAEKAAEALAAAAAABAAEAAAICTAEAOw=="></div>
                    <div class="UAXhpe">Singular Image Story</div>
                  </a>
                </div>
              </div>
            </div>
          </div>
        </div>
        <script>window.sn._setImageSrc('img-singular-1', 'data:image/jpeg;base64,abc\\x3d');</script>
      HTML

      parsed = described_class.new(html).parse

      expect(parsed[:ai_overview][:text_blocks]).to eq([
        { type: "paragraph", snippet: "Sentence one. Sentence two, continued." }
      ])
      expect(parsed[:ai_overview][:top_stories]).to eq([
        {
          title: "Singular Image Story",
          link: "https://example.com/news",
          thumbnail: "data:image/jpeg;base64,abc="
        }
      ])
    end

    it "preserves both .n6owBd paragraphs and standalone legacy [data-subtree='aimfl,mfl'] blocks in document order" do
      html = <<~HTML
        <div class="EyBRub jUja0e">
          <div class="LT6XE">
            <div class="n6owBd">Modern paragraph block.</div>
            <div><span data-subtree="aimfl,mfl">Legacy fragment block</span> with continuation text.</div>
            <div class="n6owBd">Closing modern block.</div>
          </div>
        </div>
      HTML

      parsed = described_class.new(html).parse

      expect(parsed[:ai_overview][:text_blocks]).to eq([
        { type: "paragraph", snippet: "Modern paragraph block." },
        { type: "paragraph", snippet: "Legacy fragment block with continuation text." },
        { type: "paragraph", snippet: "Closing modern block." }
      ])
    end

    it "selects the title-wrapping story link over auxiliary links and rejects non-HTTP(S) URL schemes" do
      html = <<~HTML
        <div class="EyBRub jUja0e">
          <div class="LT6XE">
            <div class="n6owBd">Summary paragraph.</div>
            <div data-sn-container>
              <div role="list">
                <div role="listitem">
                  <a href="https://example.com/author-profile">Author Badge</a>
                  <a href="https://news.example.com/real-article">
                    <div class="UAXhpe">Real Article Title</div>
                    <div class="ukHfG">2 hours ago</div>
                    <div class="mCDezf"><div class="qBL1zf">Example Times</div></div>
                  </a>
                </div>
                <div role="listitem">
                  <a href="JAVASCRIPT:alert(1)"><div class="UAXhpe">Uppercase JS XSS</div></a>
                </div>
                <div role="listitem">
                  <a href="data:text/html,<script>alert(1)</script>"><div class="UAXhpe">Data URI</div></a>
                </div>
                <div role="listitem">
                  <a href="vbscript:msgbox(1)"><div class="UAXhpe">VBScript URI</div></a>
                </div>
                <div role="listitem">
                  <a href="//cdn.example.com/protocol-relative"><div class="UAXhpe">Protocol Relative</div></a>
                </div>
              </div>
            </div>
          </div>
        </div>
      HTML

      parsed = described_class.new(html).parse
      stories = parsed[:ai_overview][:top_stories]

      expect(stories).to eq([
        {
          title: "Real Article Title",
          link: "https://news.example.com/real-article",
          source: "Example Times",
          date: "2 hours ago"
        },
        {
          title: "Protocol Relative",
          link: "https://cdn.example.com/protocol-relative"
        }
      ])
    end

    it "does not promote unrelated linked lists or auxiliary links into Top Stories" do
      html = <<~HTML
        <div class="EyBRub jUja0e">
          <div class="LT6XE">
            <div class="n6owBd">Summary paragraph.</div>
            <div role="list">
              <div role="listitem">
                <a href="https://example.com/related-1"><span class="hvNmuf">Unrelated Linked List Item</span></a>
              </div>
              <div role="listitem">
                <div class="UAXhpe">Unlinked Heading</div>
                <a href="https://example.com/share">Share Feedback</a>
              </div>
            </div>
          </div>
        </div>
      HTML

      parsed = described_class.new(html).parse
      expect(parsed[:ai_overview]).not_to have_key(:top_stories)
    end

    it "validates image URLs while preserving legitimate JPEG and PNG data URIs" do
      html = <<~HTML
        <div class="EyBRub jUja0e">
          <div class="LT6XE">
            <div class="n6owBd">Summary paragraph.</div>
            <div data-sn-container>
              <div role="list">
                <div role="listitem">
                  <a href="https://news.example.com/safe-images">
                    <div class="Ewk6Rb"><img src="data:image/jpeg;base64,/9j/4AAQSkZJRg=="></div>
                    <div class="UAXhpe">Safe Data URI Story</div>
                    <div class="mCDezf"><img src="data:image/png;base64,iVBORw0KGgo="><div class="qBL1zf">Safe News</div></div>
                  </a>
                </div>
                <div role="listitem">
                  <a href="https://news.example.com/unsafe-images">
                    <div class="Ewk6Rb"><img src="data:image/svg+xml;base64,PHN2ZyBvbmxvYWQ9YWxlcnQoMSk+PC9zdmc+"></div>
                    <div class="UAXhpe">Unsafe Image Story</div>
                    <div class="mCDezf"><img src="javascript:alert(1)"><div class="qBL1zf">Risky News</div></div>
                  </a>
                </div>
              </div>
            </div>
          </div>
        </div>
      HTML

      parsed = described_class.new(html).parse
      safe, unsafe = parsed[:ai_overview][:top_stories]

      expect(safe[:thumbnail]).to eq("data:image/jpeg;base64,/9j/4AAQSkZJRg==")
      expect(safe[:source_logo]).to eq("data:image/png;base64,iVBORw0KGgo=")
      expect(unsafe).not_to have_key(:thumbnail)
      expect(unsafe).not_to have_key(:source_logo)
    end

    it "does not classify a linked list with only a generic <time> marker as Top Stories" do
      html = <<~HTML
        <div class="EyBRub jUja0e">
          <div class="LT6XE">
            <div class="n6owBd">Timeline summary paragraph.</div>
            <div role="list">
              <div role="listitem">
                <a href="https://example.com/timeline-1"><span class="hvNmuf">Interim agreement signed</span></a>
                <time datetime="2026-06-20">June 20, 2026</time>
              </div>
              <div role="listitem">
                <a href="https://example.com/timeline-2"><div class="UAXhpe">Technical talks resumed</div></a>
                <time datetime="2026-06-22">June 22, 2026</time>
              </div>
            </div>
          </div>
        </div>
      HTML

      parsed = described_class.new(html).parse
      expect(parsed[:ai_overview]).not_to have_key(:top_stories)
    end

    it "extracts a valid fallback Top Stories card when [data-sn-container] is absent" do
      html = <<~HTML
        <div class="EyBRub jUja0e">
          <div class="LT6XE">
            <div class="n6owBd">Summary paragraph.</div>
            <div role="list">
              <div role="listitem">
                <a href="https://news.example.com/fallback-story">
                  <div class="Ewk6Rb"><img src="https://cdn.example.com/story.jpg"></div>
                  <div class="UAXhpe">Valid Fallback Top Story</div>
                  <div class="ukHfG">4 hours ago</div>
                  <div class="mCDezf"><div class="qBL1zf">Example Wire</div></div>
                </a>
              </div>
            </div>
          </div>
        </div>
      HTML

      parsed = described_class.new(html).parse
      expect(parsed[:ai_overview][:top_stories]).to eq([
        {
          title: "Valid Fallback Top Story",
          link: "https://news.example.com/fallback-story",
          source: "Example Wire",
          date: "4 hours ago",
          thumbnail: "https://cdn.example.com/story.jpg"
        }
      ])
    end

    it "returns an empty hash when no AI Overview is present" do
      html = "<html><body><div id='rso'><div class='MjjYud'><h3>Regular Result</h3></div></div></body></html>"

      expect(described_class.new(html).parse).to eq({})
    end
  end
end
