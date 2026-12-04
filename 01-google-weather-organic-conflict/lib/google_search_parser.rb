# frozen_string_literal: true

require "nokogiri"
require "uri"

class GoogleSearchParser
  GOOGLE_ORIGIN = "https://www.google.com"
  NON_ORGANIC_TAGS = %w[g-section-with-header g-scrolling-carousel g-accordion-expander].freeze
  NON_ORGANIC_CLASSES = %w[obcontainer cUnQKe related-question-pair EyBRub].freeze
  NON_ORGANIC_IDS = %w[wob_wc].freeze
  NON_ORGANIC_JSNAMES = %w[yEVEwb].freeze
  NON_ORGANIC_ATTRS = %w[data-sn-container data-text-ad].freeze
  NON_ORGANIC_MODULE_SELECTOR = [
    "#wob_wc",
    ".obcontainer",
    ".cUnQKe",
    ".related-question-pair",
    ".EyBRub",
    "g-accordion-expander",
    '[jsname="yEVEwb"]',
    "[data-sn-container]",
    "[data-text-ad]",
    "g-section-with-header",
    "g-scrolling-carousel"
  ].join(", ")
  ORGANIC_TITLE_LINK_SELECTOR = ".yuRUbf a[href]:has(h3), a[href]:has(h3), h3 a[href]"
  SOURCE_SELECTOR = ".VuuXrf"
  SNIPPET_SELECTOR = ".VwiC3b, .IsZvec"

  def initialize(html)
    @document = Nokogiri::HTML(html.to_s)
  end

  def parse
    {
      answer_box: weather_answer_box,
      organic_results: organic_results
    }
  end

  private

  attr_reader :document

  def weather_answer_box
    weather_node = document.at_css("#wob_wc")
    return nil unless weather_node

    {
      type: :weather_result,
      temperature: weather_node.at_css("#wob_tm")&.text.to_s.strip,
      unit: weather_unit(weather_node),
      precipitation: weather_node.at_css("#wob_pp")&.text.to_s.strip,
      humidity: weather_node.at_css("#wob_hm")&.text.to_s.strip,
      wind: weather_node.at_css("#wob_ws")&.text.to_s.strip,
      location: weather_node.at_css("#wob_loc")&.text.to_s.strip,
      date: weather_node.at_css("#wob_dts")&.text.to_s.strip,
      weather: weather_node.at_css("#wob_dc")&.text.to_s.strip,
    }.compact
  end

  def organic_results
    results = []

    document.css("#rso .MjjYud").each do |wrapper|
      next if nested_in_mjjyud?(wrapper) || inside_non_organic_module?(wrapper)

      entries = extract_wrapper_organic_entries(wrapper)
      owner_ids = entries.each_with_object({}) { |entry, map| map[entry[:owner].pointer_id] = true }

      entries.each do |entry|
        parsed = parse_organic_entry(entry, owner_ids)
        results << parsed if parsed
      end
    end

    results.each_with_index.map do |entry, index|
      { position: index + 1 }.merge(entry)
    end
  end

  # Identifies each distinct organic result inside a top-level `.MjjYud` wrapper by its
  # organic title link (rather than counting DOM wrappers). This guarantees:
  # - Multiple nested `.g` / `.tF2Cxc` wrappers around ONE result emit once.
  # - An ancestor `.g` representing its own result AND wrapping nested wrappers for another
  #   result preserves BOTH distinct results in order without dropping or duplicating either.
  def extract_wrapper_organic_entries(wrapper)
    title_links = eligible_title_links(wrapper)
    return [] if title_links.empty?

    link_ids = title_links.each_with_object({}) { |item, map| map[item[:link_node].pointer_id] = true }
    wrapper_has_non_organic = !wrapper.at_css(NON_ORGANIC_MODULE_SELECTOR).nil?

    title_links.filter_map do |item|
      owner = resolve_owner_container(item[:link_node], wrapper, link_ids, wrapper_has_non_organic)
      next unless owner

      item.merge(owner: owner)
    end
  end

  def eligible_title_links(wrapper)
    seen_links = {}
    seen_headings = {}

    wrapper.css(ORGANIC_TITLE_LINK_SELECTOR).filter_map do |link_node|
      next if seen_links[link_node.pointer_id] || inside_non_organic_module?(link_node)

      title_node = link_node.at_css("h3") || (link_node.parent if link_node.parent&.name == "h3")
      next unless title_node && !seen_headings[title_node.pointer_id]

      title = normalize_text(title_node.text)
      link = normalize_link(link_node["href"])
      next if title.empty? || link.nil?

      seen_links[link_node.pointer_id] = true
      seen_headings[title_node.pointer_id] = true
      { link_node: link_node, title: title, link: link }
    end
  end

  def resolve_owner_container(link_node, wrapper, all_link_ids, wrapper_has_non_organic)
    ancestors_in_wrapper = []
    current = link_node.parent
    while current && current != wrapper
      ancestors_in_wrapper << current if organic_container_element?(current) && !inside_non_organic_module?(current)
      current = current.parent
    end

    if ancestors_in_wrapper.empty?
      return wrapper_has_non_organic ? nil : wrapper
    end

    # Start from the nearest owning card, and expand to an outer organic wrapper ONLY
    # while that outer wrapper owns exclusively this single organic result (no other title link).
    owner = ancestors_in_wrapper.first
    ancestors_in_wrapper[1..].each do |outer|
      break unless single_result_container?(outer, link_node.pointer_id, all_link_ids)

      owner = outer
    end
    owner
  end

  def single_result_container?(container, target_link_id, all_link_ids)
    other_links = container.css(ORGANIC_TITLE_LINK_SELECTOR).any? do |a|
      all_link_ids[a.pointer_id] && a.pointer_id != target_link_id
    end
    !other_links
  end

  def organic_container_element?(element)
    return false unless element.element?

    classes = element["class"].to_s.split
    classes.include?("tF2Cxc") || (element.name == "div" && classes.include?("g"))
  end

  def parse_organic_entry(entry, all_owner_ids)
    owner = entry[:owner]
    {
      title: entry[:title],
      link: entry[:link],
      source: present_text(scoped_descendant_text(owner, SOURCE_SELECTOR, all_owner_ids)),
      snippet: present_text(scoped_descendant_text(owner, SNIPPET_SELECTOR, all_owner_ids))
    }.compact
  end

  # Searches within `owner` for metadata while excluding non-organic subtrees AND
  # any nested subtree owned by a different distinct organic result.
  def scoped_descendant_text(owner, selector, all_owner_ids)
    owner_id = owner.pointer_id
    match = owner.css(selector).find do |el|
      !inside_non_organic_module?(el) && !inside_other_owned_result?(el, owner_id, all_owner_ids)
    end
    match&.text
  end

  def inside_other_owned_result?(node, current_owner_id, all_owner_ids)
    current = node
    while current && current.pointer_id != current_owner_id
      return true if all_owner_ids[current.pointer_id]

      current = current.parent
    end
    false
  end

  def nested_in_mjjyud?(node)
    node.ancestors.any? { |ancestor| ancestor["class"].to_s.split.include?("MjjYud") }
  end

  def inside_non_organic_module?(node)
    return true if non_organic_element?(node)

    node.ancestors.any? { |ancestor| non_organic_element?(ancestor) }
  end

  def non_organic_element?(element)
    return false unless element.element?

    NON_ORGANIC_TAGS.include?(element.name) ||
      NON_ORGANIC_IDS.include?(element["id"]) ||
      NON_ORGANIC_JSNAMES.include?(element["jsname"]) ||
      NON_ORGANIC_ATTRS.any? { |attr| element.key?(attr) } ||
      !(element["class"].to_s.split & NON_ORGANIC_CLASSES).empty?
  end

  def weather_unit(weather_node)
    label = weather_node.at_css('.wob-unit span[aria-label*="Fahrenheit"]')&.[]("aria-label")
    return "Fahrenheit" if label&.include?("Fahrenheit")

    weather_node.at_css(".wob-unit .wob_t")&.text.to_s.strip
  end

  def normalize_text(text)
    text.to_s.strip
  end

  def present_text(text)
    cleaned = normalize_text(text)
    cleaned.empty? ? nil : cleaned
  end

  def normalize_link(href)
    return nil if href.nil?

    cleaned = href.strip
    return nil if cleaned.empty? || cleaned.start_with?("#")

    if cleaned.start_with?("/url?") || cleaned.start_with?("#{GOOGLE_ORIGIN}/url?")
      target = extract_redirect_target(cleaned)
      return target if target
    end

    valid_http_url?(cleaned) ? cleaned : nil
  end

  def extract_redirect_target(raw_url)
    uri = URI.parse(raw_url)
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
