# frozen_string_literal: true

require "nokogiri"
require "uri"

class GoogleAiOverviewParser
  GOOGLE_ORIGIN = "https://www.google.com"
  AI_OVERVIEW_SELECTOR = ".EyBRub.jUja0e:has(.LT6XE), .em0bhd.EyBRub:has(.niO4u)"
  PARAGRAPH_SELECTOR = ".n6owBd"
  LEGACY_FRAGMENT_SELECTOR = '[data-subtree="aimfl,mfl"]'
  INLINE_CITATION_SELECTOR = 'span.WBgIic, span.DHPVt, button[data-amic], [data-amic="true"], button, svg, script, style'
  TOP_STORIES_SELECTOR = '[data-sn-container] [role="listitem"]'
  FALLBACK_TOP_STORIES_SELECTOR = '[role="list"] [role="listitem"]'
  TILE_TITLE_SELECTOR = '.UAXhpe, [id*="tile_title"], .hvNmuf'
  TILE_LINK_SELECTOR = 'a[href]:has(.UAXhpe), a[href]:has([id*="tile_title"]), a[href]:has(.hvNmuf)'
  TILE_SOURCE_SELECTOR = ".mCDezf .qBL1zf, .qBL1zf, .mCDezf .b8Mgaf > div:first-child"
  TILE_DATE_SELECTOR = ".ukHfG, time"
  TILE_THUMBNAIL_SELECTOR = ".Ewk6Rb img, img.HkNHyd"
  TILE_SOURCE_LOGO_SELECTOR = ".mCDezf img, img.sGgDgb"
  FALLBACK_STORY_EVIDENCE_SELECTOR = "#{TILE_SOURCE_SELECTOR}, .ukHfG, #{TILE_THUMBNAIL_SELECTOR}, #{TILE_SOURCE_LOGO_SELECTOR}"
  PLACEHOLDER_GIF_PREFIX = "data:image/gif;base64,R0lGODlhAQAB"
  SAFE_IMAGE_DATA_URI_REGEX = /\Adata:image\/(?:jpeg|jpg|png);base64,[A-Za-z0-9+\/=]+\z/i
  DEFERRED_IMAGES_REGEX = /var\s+s=['"](data:image\/[^'"]+)['"]\s*;\s*var\s+ii=\[([^\]]+)\]\s*;\s*_setImagesSrc/
  SINGULAR_DEFERRED_IMAGE_REGEX = /_setImageSrc\(\s*['"]([^'"]+)['"]\s*,\s*['"](data:image\/[^'"]+)['"]\s*\)/

  def initialize(html)
    @html = html.to_s
    @document = Nokogiri::HTML(@html)
  end

  def parse
    {
      ai_overview: ai_overview
    }.compact
  end

  private

  attr_reader :html, :document

  def ai_overview
    return nil unless ai_overview_node

    blocks = text_blocks
    stories = top_stories
    return nil if blocks.empty? && stories.empty?

    {
      text_blocks: (blocks unless blocks.empty?),
      top_stories: (stories unless stories.empty?)
    }.compact
  end

  def ai_overview_node
    @ai_overview_node ||= document.at_css(AI_OVERVIEW_SELECTOR)
  end

  def text_blocks
    paragraph_nodes.filter_map do |node|
      snippet = extract_clean_text(node)
      next if snippet.empty?

      {
        type: "paragraph",
        snippet: snippet
      }
    end
  end

  def paragraph_nodes
    seen = {}
    selected = []

    ai_overview_node.css("#{PARAGRAPH_SELECTOR}, #{LEGACY_FRAGMENT_SELECTOR}").each do |node|
      next if inside_top_stories?(node)

      target = resolve_paragraph_container(node)
      next if target.nil? || seen[target.pointer_id]

      seen[target.pointer_id] = true
      selected << target
    end

    selected
  end

  def resolve_paragraph_container(node)
    return node if node["class"].to_s.split.include?("n6owBd")
    return nil if node.ancestors.any? { |a| a["class"].to_s.split.include?("n6owBd") }

    parent = node.parent
    if liftable_legacy_parent?(parent)
      parent
    else
      node
    end
  end

  def liftable_legacy_parent?(parent)
    return false unless parent && %w[div p].include?(parent.name)
    return false if parent == ai_overview_node || inside_top_stories?(parent)
    return false if parent.at_css("#{PARAGRAPH_SELECTOR}, [data-sn-container], ul, ol, table")

    true
  end

  def inside_top_stories?(node)
    node.ancestors.any? { |ancestor| ancestor.key?("data-sn-container") }
  end

  def extract_clean_text(node)
    clone = node.dup
    clone.css(INLINE_CITATION_SELECTOR).each { |citation| citation.replace(" ") }
    normalize_whitespace(clone.text).gsub(/\s+([,.;:!?])/, '\1')
  end

  def top_stories
    seen_links = {}

    top_story_nodes.filter_map do |card|
      link_node = card.at_css(TILE_LINK_SELECTOR)
      next unless link_node

      title = extract_tile_title(card)
      link = extract_tile_link(link_node)
      next if title.empty? || link.nil? || seen_links[link]

      seen_links[link] = true

      {
        title: title,
        link: link,
        source: extract_optional_text(card, TILE_SOURCE_SELECTOR),
        date: extract_optional_text(card, TILE_DATE_SELECTOR),
        thumbnail: resolve_image_src(card.at_css(TILE_THUMBNAIL_SELECTOR)),
        source_logo: resolve_image_src(card.at_css(TILE_SOURCE_LOGO_SELECTOR))
      }.compact
    end
  end

  def top_story_nodes
    nodes = ai_overview_node.css(TOP_STORIES_SELECTOR)
    return nodes unless nodes.empty?

    ai_overview_node.css(FALLBACK_TOP_STORIES_SELECTOR).select do |card|
      card.at_css(TILE_LINK_SELECTOR) && card.at_css(FALLBACK_STORY_EVIDENCE_SELECTOR)
    end
  end

  def extract_tile_title(card)
    title_node = card.at_css(TILE_TITLE_SELECTOR)
    normalize_whitespace(title_node&.text)
  end

  def extract_tile_link(link_node)
    href = normalize_link(link_node["href"])
    return href if href && !google_redirect_or_goto?(href)

    ping_target = extract_redirect_target(link_node["ping"])
    ping_target || href
  end

  def extract_optional_text(card, selector)
    text = normalize_whitespace(card.at_css(selector)&.text)
    text.empty? ? nil : text
  end

  def resolve_image_src(img_node)
    return nil unless img_node

    deferred = img_node["id"] && deferred_image_sources[img_node["id"]]
    normalized_deferred = normalize_image_src(deferred)
    return normalized_deferred if normalized_deferred

    [img_node["data-src"], img_node["src"]].each do |src|
      normalized = normalize_image_src(src)
      return normalized if normalized
    end
    nil
  end

  def normalize_image_src(src)
    return nil if src.nil?

    cleaned = src.strip
    return nil if cleaned.empty? || cleaned.start_with?(PLACEHOLDER_GIF_PREFIX)
    return cleaned if cleaned.match?(SAFE_IMAGE_DATA_URI_REGEX)

    candidate = cleaned.start_with?("//") ? "https:#{cleaned}" : cleaned
    valid_http_url?(candidate) ? candidate : nil
  end

  def deferred_image_sources
    @deferred_image_sources ||= begin
      sources = {}
      html.scan(DEFERRED_IMAGES_REGEX) do |raw_src, raw_ids|
        decoded = unescape_js_hex(raw_src)
        raw_ids.scan(/['"]([^'"]+)['"]/).flatten.each do |id|
          sources[id] = decoded
        end
      end
      html.scan(SINGULAR_DEFERRED_IMAGE_REGEX) do |id, raw_src|
        sources[id] ||= unescape_js_hex(raw_src)
      end
      sources
    end
  end

  def unescape_js_hex(value)
    value.gsub(/\\x([0-9a-fA-F]{2})/) { Regexp.last_match(1).to_i(16).chr }
  end

  def normalize_whitespace(text)
    text.to_s.tr("\u00A0", " ").gsub(/\s+/, " ").strip
  end

  def normalize_link(href)
    return nil if href.nil?

    cleaned = href.strip
    return nil if cleaned.empty? || cleaned.start_with?("#")

    if cleaned.start_with?("/url?") || cleaned.start_with?("#{GOOGLE_ORIGIN}/url?")
      target = extract_redirect_target(cleaned)
      return target if target
    end

    candidate = if cleaned.start_with?("//")
                  "https:#{cleaned}"
                elsif cleaned.start_with?("/")
                  "#{GOOGLE_ORIGIN}#{cleaned}"
                else
                  cleaned
                end

    valid_http_url?(candidate) ? candidate : nil
  end

  def google_redirect_or_goto?(url)
    url.start_with?("#{GOOGLE_ORIGIN}/goto", "#{GOOGLE_ORIGIN}/url?")
  end

  def extract_redirect_target(raw_url)
    return nil if raw_url.nil? || raw_url.strip.empty?

    uri = URI.parse(raw_url.strip)
    return nil unless uri.query

    pairs = URI.decode_www_form(uri.query)
    candidate = pairs.assoc("url")&.last || pairs.assoc("q")&.last
    return nil if candidate.nil? || candidate.strip.empty?

    normalized = candidate.strip
    valid_http_url?(normalized) ? normalized : nil
  rescue ArgumentError, URI::InvalidURIError
    nil
  end

  def valid_http_url?(url)
    uri = URI.parse(url)
    uri.is_a?(URI::HTTP) && !uri.host.to_s.empty?
  rescue URI::InvalidURIError
    false
  end
end
