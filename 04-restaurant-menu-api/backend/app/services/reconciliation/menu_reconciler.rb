# frozen_string_literal: true

module Reconciliation
  # LAYER B: Evidence-backed multi-source restaurant menu reconciler.
  # Guarantees:
  # 1. Zero cross-branch merges (via EntityMatcher identity gate; no arbitrary skip bypass).
  # 2. Preserves distinct menus (Lunch vs Dinner) and dish variants per price_context.
  # 3. Separates `price_context` (`dine_in` vs `delivery_doordash` vs `pickup`) so
  #    delivery markups coexist cleanly instead of causing false price conflicts.
  # 4. Deliberately abstains (`abstained_conflict` / `needs_review`) when two verified
  #    sources disagree on the same (menu, dish, variant, price_context) price by > $0.50.
  # 5. Non-destructive partial refresh: missing items during partial/degraded refreshes
  #    (including same-item-count partial refreshes when a source or category drops out)
  #    are preserved as `freshness: "stale"` rather than silently deleted.
  class MenuReconciler
    SAME_CONTEXT_CONFLICT_TOLERANCE = 0.50

    SOURCE_PRIORITY = {
      "first_party_extract" => 1,
      "google_knowledge_graph" => 2,
      "yelp_full_menu" => 3,
      "doordash_store" => 4
    }.freeze

    def initialize(
      place:,
      source_payloads:,
      failed_sources: [],
      previous_snapshot: nil,
      partial_refresh: nil,
      refreshed_at: Time.current
    )
      @place = place.transform_keys(&:to_s)
      @source_payloads = Array(source_payloads)
      @failed_sources = Array(failed_sources)
      @previous_snapshot = previous_snapshot
      @explicit_partial_refresh = partial_refresh
      @refreshed_at = refreshed_at
    end

    def reconcile
      accepted_sources = []
      rejected_sources = []

      @source_payloads.each do |payload|
        p = payload.transform_keys(&:to_s)
        if canonical_kg_payload?(p)
          accepted_sources << p.merge("identity_confidence" => 1.0, "identity_reasons" => ["canonical_place_id"])
          next
        end

        decision = EntityMatcher.match(@place, p["candidate_identity"] || {})
        if decision.matched
          accepted_sources << p.merge(
            "identity_confidence" => decision.confidence,
            "identity_reasons" => decision.reasons,
            "identity_distance_meters" => decision.distance_meters
          )
        else
          rejected_sources << {
            "source" => p["source"],
            "source_url" => p["source_url"],
            "candidate_name" => p.dig("candidate_identity", "name"),
            "candidate_address" => p.dig("candidate_identity", "address"),
            "confidence" => decision.confidence,
            "distance_meters" => decision.distance_meters,
            "reasons" => decision.reasons
          }
        end
      end

      menus_index = {}
      conflicts = []
      highlights = []

      accepted_sources.sort_by { |s| SOURCE_PRIORITY.fetch(s["source"], 99) }.each do |src|
        highlights.concat(Array(src["highlights"]))
        price_context = src["price_context"].presence || default_context_for(src["source"])

        Array(src["menus"]).each do |menu|
          menu_name = canonical_menu_name(menu["name"])
          menu_key = normalize_key(menu_name)
          menus_index[menu_key] ||= { "name" => menu_name, "categories" => {} }

          Array(menu["categories"]).each do |cat|
            cat_name = cat["name"].to_s.strip.presence || "Menu"
            cat_key = normalize_key(cat_name)
            menus_index[menu_key]["categories"][cat_key] ||= { "name" => cat_name, "items" => {} }

            Array(cat["items"]).each do |item|
              merge_item!(
                menu_key: menu_key,
                menu_name: menu_name,
                category_bucket: menus_index[menu_key]["categories"][cat_key],
                raw_item: item,
                source: src["source"],
                source_url: src["source_url"],
                price_context: price_context
              )
            end
          end
        end
      end

      # Finalize prices & variants, detect same-context conflicts, and compute delivery markup stats
      finalized_menus, markup_deltas = finalize_menus!(menus_index, conflicts)

      # Non-destructive partial-refresh detection (including same-item-count partial refreshes!)
      partial_refresh = detect_partial_refresh(
        accepted_sources: accepted_sources,
        rejected_sources: rejected_sources,
        finalized_menus: finalized_menus
      )
      stale_preserved_count = 0
      stale_contexts_preserved = 0
      stale_variant_contexts_preserved = 0
      stale_variants_preserved = 0
      price_changes_recorded = []

      if @previous_snapshot.present?
        stale_preserved_count, stale_contexts_preserved, stale_variant_contexts_preserved, stale_variants_preserved, price_changes_recorded = reconcile_with_previous!(
          finalized_menus,
          partial_refresh: partial_refresh
        )
      end

      menu_status = determine_menu_status(finalized_menus, highlights)

      {
        "google_place_id" => @place["google_place_id"],
        "place" => @place,
        "menu_status" => menu_status,
        "menus" => finalized_menus,
        "highlights" => highlights.uniq { |h| normalize_key(h["name"]) },
        "conflicts" => conflicts,
        "rejected_sources" => rejected_sources,
        "failed_sources" => @failed_sources,
        "source_coverage" => build_source_coverage(accepted_sources, partial_refresh: partial_refresh),
        "delivery_markup_summary" => build_markup_summary(markup_deltas),
        "refresh_metadata" => {
          "refreshed_at" => @refreshed_at.iso8601,
          "partial_refresh" => partial_refresh,
          "stale_items_preserved" => stale_preserved_count,
          "stale_price_contexts_preserved" => stale_contexts_preserved,
          "stale_variant_contexts_preserved" => stale_variant_contexts_preserved,
          "stale_variants_preserved" => stale_variants_preserved,
          "price_changes" => price_changes_recorded
        }
      }
    end

    private

    # Only canonical Google Knowledge Graph payloads bound to this exact google_place_id
    # (or lacking a mismatched google_place_id) may bypass external location matching.
    def canonical_kg_payload?(payload)
      return false unless payload["source"] == "google_knowledge_graph"

      payload_pid = payload["google_place_id"].presence
      payload_pid.nil? || payload_pid == @place["google_place_id"]
    end

    def detect_partial_refresh(accepted_sources:, rejected_sources:, finalized_menus:)
      return @explicit_partial_refresh unless @explicit_partial_refresh.nil?
      return true if @failed_sources.any?
      return false unless @previous_snapshot.present?
      return true if rejected_sources.any?
      return true if previous_item_count.positive? && count_items(finalized_menus) < previous_item_count
      return true if previous_sources_dropped?(accepted_sources)
      return true if previous_categories_dropped?(finalized_menus)

      false
    end

    def build_source_coverage(accepted_sources, partial_refresh:)
      coverage = accepted_sources.map do |s|
        {
          "source" => s["source"],
          "source_url" => s["source_url"],
          "price_context" => s["price_context"].presence || default_context_for(s["source"]),
          "identity_confidence" => s["identity_confidence"],
          "identity_reasons" => s["identity_reasons"],
          "freshness" => "fresh",
          "last_observed_at" => @refreshed_at.iso8601
        }
      end

      if partial_refresh && @previous_snapshot.present?
        present_channels = coverage.map { |c| [c["source"], c["price_context"]] }
        Array(@previous_snapshot["source_coverage"]).each do |prev|
          ctx = prev["price_context"].presence || default_context_for(prev["source"])
          next if present_channels.include?([prev["source"], ctx])

          coverage << prev.deep_dup.merge(
            "price_context" => ctx,
            "freshness" => "stale",
            "last_observed_at" => prev["last_observed_at"] || @previous_snapshot.dig("refresh_metadata", "refreshed_at")
          ).compact
          present_channels << [prev["source"], ctx]
        end
      end

      coverage
    end

    def previous_sources_dropped?(accepted_sources)
      prev_channels = Array(@previous_snapshot["source_coverage"]).map do |s|
        [s["source"], s["price_context"].presence || default_context_for(s["source"])]
      end.uniq
      return false if prev_channels.empty?

      curr_channels = accepted_sources.map do |s|
        [s["source"], s["price_context"].presence || default_context_for(s["source"])]
      end.uniq
      (prev_channels - curr_channels).any?
    end

    def previous_categories_dropped?(finalized_menus)
      prev_pairs = extract_menu_category_pairs(Array(@previous_snapshot["menus"]))
      return false if prev_pairs.empty?

      curr_pairs = extract_menu_category_pairs(finalized_menus)
      (prev_pairs - curr_pairs).any?
    end

    def extract_menu_category_pairs(menus)
      menus.flat_map do |m|
        m_key = normalize_key(m["name"])
        Array(m["categories"]).map { |c| [m_key, normalize_key(c["name"])] }
      end.uniq
    end

    def merge_item!(menu_key:, menu_name:, category_bucket:, raw_item:, source:, source_url:, price_context:)
      name = raw_item["name"].to_s.strip
      return if name.empty?

      item_key = normalize_dish_key(name)
      existing = category_bucket["items"][item_key]

      unless existing
        existing = {
          "name" => name,
          "description" => raw_item["description"],
          "variant_claims" => Hash.new { |h, k| h[k] = [] },
          "price_claims" => Hash.new { |h, k| h[k] = [] },
          "provenance" => [],
          "freshness" => "fresh",
          "menu_name" => menu_name,
          "category_name" => category_bucket["name"]
        }
        category_bucket["items"][item_key] = existing
      end

      existing["description"] ||= raw_item["description"]

      raw_variants = Array(raw_item["variants"])
      if raw_variants.any?
        existing["variant_claims"][price_context] << {
          "variants" => raw_variants,
          "source" => source,
          "source_url" => source_url
        }.compact
      end

      unless existing["provenance"].any? { |p| p["source"] == source && p["price_context"] == price_context }
        existing["provenance"] << {
          "source" => source,
          "source_url" => source_url,
          "price_context" => price_context,
          "observed_at" => @refreshed_at.iso8601
        }.compact
      end

      if !raw_item["price"].nil? || raw_item["price_text"].present?
        existing["price_claims"][price_context] << {
          "price" => raw_item["price"]&.to_f,
          "price_text" => raw_item["price_text"] || PriceParser.format_usd(raw_item["price"]),
          "source" => source,
          "source_url" => source_url
        }.compact
      end
    end

    def finalize_menus!(menus_index, conflicts)
      markup_deltas = []

      menus_index.each_value do |menu_hash|
        consolidate_cross_category_dishes!(menu_hash)
      end

      finalized = menus_index.values.map do |menu_hash|
        categories = menu_hash["categories"].values.filter_map do |cat_hash|
          next if cat_hash["items"].empty?

          items = cat_hash["items"].values.map do |item|
            build_final_item(item, conflicts, markup_deltas)
          end

          { "name" => cat_hash["name"], "items" => items }
        end

        { "name" => menu_hash["name"], "categories" => categories }
      end.reject { |m| m["categories"].empty? }

      [finalized, markup_deltas]
    end

    def consolidate_cross_category_dishes!(menu_hash)
      seen_by_dish = {}
      menu_hash["categories"].each_value do |cat_hash|
        cat_hash["items"].keys.each do |item_key|
          item = cat_hash["items"][item_key]
          if seen_by_dish.key?(item_key)
            target = seen_by_dish[item_key]
            item["price_claims"].each { |ctx, claims| target["price_claims"][ctx].concat(claims) }
            item["variant_claims"].each { |ctx, vclaims| target["variant_claims"][ctx].concat(vclaims) }
            item["provenance"].each do |prov|
              unless target["provenance"].any? { |p| p["source"] == prov["source"] && p["price_context"] == prov["price_context"] }
                target["provenance"] << prov
              end
            end
            target["description"] ||= item["description"]
            cat_hash["items"].delete(item_key)
          else
            seen_by_dish[item_key] = item
          end
        end
      end
    end

    def build_final_item(item, conflicts, markup_deltas)
      prices_by_context = {}
      variants_by_context = {}
      has_conflict = false

      all_contexts = (item["price_claims"].keys + item["variant_claims"].keys).uniq

      all_contexts.each do |context|
        claims = item["price_claims"][context] || []
        vclaims = item["variant_claims"][context] || []

        variant_conflict = detect_variant_conflict(vclaims)
        if variant_conflict
          has_conflict = true
          prices_by_context[context] = {
            "price" => nil,
            "price_text" => nil,
            "status" => "abstained_conflict",
            "conflicting_variant" => variant_conflict[:label],
            "competing_claims" => variant_conflict[:competing_claims]
          }
          conflicts << {
            "menu" => item["menu_name"],
            "category" => item["category_name"],
            "item_name" => item["name"],
            "price_context" => context,
            "variant_label" => variant_conflict[:label],
            "reason" => "same_context_variant_price_contradiction",
            "spread_usd" => variant_conflict[:spread_usd],
            "competing_claims" => variant_conflict[:competing_claims]
          }
          next
        end

        if vclaims.any?
          winning_vclaim = vclaims.min_by { |vc| SOURCE_PRIORITY.fetch(vc["source"], 99) }
          prov = {
            "source" => winning_vclaim["source"],
            "source_url" => winning_vclaim["source_url"],
            "price_context" => context,
            "observed_at" => @refreshed_at.iso8601
          }.compact
          variants_by_context[context] = Array(winning_vclaim["variants"]).map do |v|
            v.deep_dup.merge(
              "freshness" => "fresh",
              "provenance" => v["provenance"] || prov
            )
          end
        end

        next if claims.empty?

        numeric_claims = claims.reject { |c| c["price"].nil? }
        if numeric_claims.empty?
          first_claim = claims.first
          prices_by_context[context] = {
            "price" => nil,
            "price_text" => first_claim["price_text"],
            "status" => "verified",
            "freshness" => "fresh",
            "source" => first_claim["source"],
            "source_url" => first_claim["source_url"],
            "observed_at" => @refreshed_at.iso8601
          }.compact
          next
        end

        prices = numeric_claims.map { |c| c["price"] }
        spread = prices.max - prices.min

        if spread > SAME_CONTEXT_CONFLICT_TOLERANCE
          has_conflict = true
          prices_by_context[context] = {
            "price" => nil,
            "price_text" => nil,
            "status" => "abstained_conflict",
            "competing_claims" => numeric_claims
          }
          conflicts << {
            "menu" => item["menu_name"],
            "category" => item["category_name"],
            "item_name" => item["name"],
            "price_context" => context,
            "reason" => "same_context_price_contradiction",
            "spread_usd" => spread.round(2),
            "competing_claims" => numeric_claims
          }
        else
          winner = numeric_claims.min_by { |c| SOURCE_PRIORITY.fetch(c["source"], 99) }
          prices_by_context[context] = {
            "price" => winner["price"],
            "price_text" => winner["price_text"],
            "status" => "verified",
            "freshness" => "fresh",
            "source" => winner["source"],
            "source_url" => winner["source_url"],
            "observed_at" => @refreshed_at.iso8601
          }.compact
        end
      end

      dine_in_price = prices_by_context.dig("dine_in", "price")
      delivery_price = prices_by_context.dig("delivery_doordash", "price")
      delivery_markup_pct = nil
      if dine_in_price && dine_in_price.positive? && delivery_price && delivery_price.positive?
        delivery_markup_pct = (((delivery_price - dine_in_price) / dine_in_price) * 100.0).round(1)
        markup_deltas << {
          "item_name" => item["name"],
          "dine_in" => dine_in_price,
          "delivery_doordash" => delivery_price,
          "markup_pct" => delivery_markup_pct
        }
      end

      primary_context_key = prices_by_context.key?("dine_in") ? "dine_in" : prices_by_context.keys.first
      primary_context = primary_context_key ? prices_by_context[primary_context_key] : nil
      primary_price = primary_context && primary_context["status"] == "verified" ? primary_context["price"] : nil
      primary_price_text = primary_context && primary_context["status"] == "verified" ? primary_context["price_text"] : nil
      primary_variants = variants_by_context[primary_context_key] || variants_by_context.values.first

      out = {
        "name" => item["name"],
        "price" => primary_price,
        "price_text" => primary_price_text,
        "description" => item["description"],
        "variants" => (primary_variants if primary_variants&.any?),
        "variants_by_context" => (variants_by_context unless variants_by_context.empty?),
        "price_status" => has_conflict ? "abstained_conflict" : (primary_context ? "verified" : "unpriced"),
        "needs_review" => has_conflict,
        "prices_by_context" => prices_by_context,
        "delivery_markup_pct" => delivery_markup_pct,
        "freshness" => item["freshness"],
        "provenance" => item["provenance"]
      }.compact
      out["needs_review"] = has_conflict
      out
    end

    def detect_variant_conflict(vclaims)
      return nil if vclaims.size < 2

      by_label = Hash.new { |h, k| h[k] = [] }
      vclaims.each do |vc|
        Array(vc["variants"]).each do |v|
          label = v["label"].to_s.strip
          next if label.empty? || v["price"].nil?

          by_label[normalize_key(label)] << {
            "label" => label,
            "price" => v["price"].to_f,
            "price_text" => v["price_text"] || PriceParser.format_usd(v["price"].to_f),
            "source" => vc["source"],
            "source_url" => vc["source_url"]
          }.compact
        end
      end

      by_label.each_value do |entries|
        next if entries.size < 2

        prices = entries.map { |e| e["price"] }
        spread = prices.max - prices.min
        if spread > SAME_CONTEXT_CONFLICT_TOLERANCE
          return {
            label: entries.first["label"],
            spread_usd: spread.round(2),
            competing_claims: entries
          }
        end
      end

      nil
    end

    def reconcile_with_previous!(finalized_menus, partial_refresh:)
      stale_preserved = 0
      stale_contexts_preserved = 0
      stale_variant_contexts_preserved = 0
      stale_variants_preserved = 0
      price_changes = []

      prev_menus = Array(@previous_snapshot["menus"])
      current_lookup = {}
      finalized_menus.each do |m|
        m_key = normalize_key(m["name"])
        m["categories"].each do |c|
          c["items"].each do |it|
            current_lookup[[m_key, normalize_dish_key(it["name"])]] = it
          end
        end
      end

      prev_menus.each do |pm|
        m_key = normalize_key(pm["name"])
        target_menu = finalized_menus.find { |m| normalize_key(m["name"]) == m_key }

        Array(pm["categories"]).each do |pc|
          Array(pc["items"]).each do |prev_item|
            d_key = normalize_dish_key(prev_item["name"])
            curr_item = current_lookup[[m_key, d_key]]

            if curr_item
              prev_price = prev_item["price"]
              curr_price = curr_item["price"]
              if prev_price && curr_price && (curr_price - prev_price).abs > 0.01
                curr_item["previous_price"] = prev_price
                price_changes << {
                  "menu" => pm["name"],
                  "item_name" => curr_item["name"],
                  "previous_price" => prev_price,
                  "new_price" => curr_price,
                  "provenance" => curr_item["provenance"]
                }
              end

              # Price-context, variant-context, AND individual variant stale preservation
              # during partial refresh:
              if partial_refresh
                curr_prices = (curr_item["prices_by_context"] ||= {})
                (prev_item["prices_by_context"] || {}).each do |ctx, prev_claim|
                  next if curr_prices.key?(ctx)
                  next unless prev_claim.is_a?(Hash) && prev_claim["status"] == "verified"

                  curr_prices[ctx] = prev_claim.deep_dup.merge(
                    "freshness" => "stale",
                    "stale_reason" => "source_missing_during_partial_refresh"
                  )
                  stale_contexts_preserved += 1
                end

                prev_vbc = prev_item["variants_by_context"] || {}
                if prev_vbc.any?
                  curr_vbc = (curr_item["variants_by_context"] ||= {})
                  prev_vbc.each do |ctx, prev_variants|
                    if !curr_vbc.key?(ctx)
                      curr_vbc[ctx] = Array(prev_variants).map do |v|
                        v.deep_dup.merge(
                          "freshness" => "stale",
                          "stale_reason" => "source_missing_during_partial_refresh"
                        )
                      end
                      stale_variant_contexts_preserved += 1
                      stale_variants_preserved += Array(prev_variants).size
                    else
                      existing_labels = Array(curr_vbc[ctx]).map { |v| normalize_key(v["label"]) }
                      Array(prev_variants).each do |pv|
                        next if existing_labels.include?(normalize_key(pv["label"]))

                        stale_variant = pv.deep_dup.merge(
                          "freshness" => "stale",
                          "stale_reason" => "variant_missing_during_partial_refresh"
                        )
                        stale_variant["provenance"] ||= Array(prev_item["provenance"]).find { |pr| pr["price_context"] == ctx } || Array(prev_item["provenance"]).first
                        curr_vbc[ctx] << stale_variant
                        stale_variants_preserved += 1
                      end
                    end
                  end

                  primary_ctx = curr_prices.key?("dine_in") ? "dine_in" : curr_prices.keys.first
                  synced_primary = curr_vbc[primary_ctx] || curr_vbc.values.first
                  curr_item["variants"] = synced_primary if synced_primary&.any?
                end
              end
            elsif partial_refresh
              unless target_menu
                target_menu = { "name" => pm["name"], "categories" => [] }
                finalized_menus << target_menu
              end
              target_cat = target_menu["categories"].find { |c| normalize_key(c["name"]) == normalize_key(pc["name"]) }
              unless target_cat
                target_cat = { "name" => pc["name"], "items" => [] }
                target_menu["categories"] << target_cat
              end

              preserved = prev_item.deep_dup
              preserved["freshness"] = "stale"
              preserved["stale_reason"] = "missing_during_partial_refresh"
              target_cat["items"] << preserved
              stale_preserved += 1
            end
          end
        end
      end

      [stale_preserved, stale_contexts_preserved, stale_variant_contexts_preserved, stale_variants_preserved, price_changes]
    end

    def build_markup_summary(deltas)
      return { "paired_items" => 0, "avg_markup_pct" => nil, "max_markup_pct" => nil, "samples" => [] } if deltas.empty?

      pcts = deltas.map { |d| d["markup_pct"] }
      {
        "paired_items" => deltas.size,
        "avg_markup_pct" => (pcts.sum / pcts.size).round(1),
        "max_markup_pct" => pcts.max.round(1),
        "samples" => deltas.first(5)
      }
    end

    def determine_menu_status(menus, highlights)
      return "multiple_menus" if menus.size > 1
      return "single_menu" if menus.size == 1
      return "highlights_only" unless highlights.empty?

      "no_data"
    end

    def previous_item_count
      return 0 unless @previous_snapshot.present?

      count_items(Array(@previous_snapshot["menus"]))
    end

    def count_items(menus)
      menus.sum { |m| Array(m["categories"]).sum { |c| Array(c["items"]).size } }
    end

    def default_context_for(source)
      source == "doordash_store" ? "unknown_doordash" : "dine_in"
    end

    def canonical_menu_name(name)
      cleaned = name.to_s.strip
      cleaned.empty? ? "Main Menu" : cleaned
    end

    def normalize_key(text)
      text.to_s.downcase.gsub(/[^a-z0-9]+/, " ").strip
    end

    def normalize_dish_key(name)
      name.to_s.downcase.gsub(/[’'`]/, "").gsub(/[^a-z0-9]+/, " ").strip
    end
  end
end
