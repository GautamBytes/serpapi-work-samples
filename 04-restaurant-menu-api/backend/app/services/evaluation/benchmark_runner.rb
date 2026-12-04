# frozen_string_literal: true

module Evaluation
  # Deterministic 28-case local evaluation harness (1 real downloaded first-party HTML
  # menu with synthetic third-party overlays + 27 synthetic test fixtures).
  # Every metric and percentage is calculated strictly from actual test assertions.
  class BenchmarkRunner
    def self.run
      cases = Corpus.all_cases
      per_case = []
      totals = {
        restaurants_evaluated: cases.size,
        real_html_backed_cases: cases.count { |c| c[:fixture_origin] == "real_downloaded_html_with_synthetic_overlays" },
        synthetic_fixture_cases: cases.count { |c| c[:fixture_origin] != "real_downloaded_html_with_synthetic_overlays" },
        cases_passed: 0,
        wrong_merges: 0,
        wrong_prices: 0,
        expected_cross_branch_rejections: 0,
        actual_cross_branch_rejections: 0,
        expected_abstentions: 0,
        actual_abstentions: 0,
        partial_refresh_cases: 0,
        partial_refresh_preserved_ok: 0,
        verified_price_changes_tracked: 0
      }
      synthetic_markups = []

      cases.each do |tc|
        reconciled = Reconciliation::MenuReconciler.new(
          place: tc[:place],
          source_payloads: tc[:source_payloads]
        ).reconcile

        final_result = reconciled
        if tc[:partial_refresh_payloads]
          totals[:partial_refresh_cases] += 1
          final_result = Reconciliation::MenuReconciler.new(
            place: tc[:place],
            source_payloads: tc[:partial_refresh_payloads],
            failed_sources: tc[:partial_refresh_failed_sources],
            previous_snapshot: reconciled
          ).reconcile
        end

        exp = tc[:expected]
        case_errors = []

        if final_result["menu_status"] != exp[:menu_status]
          case_errors << "expected status #{exp[:menu_status]}, got #{final_result['menu_status']}"
        end

        all_items = flatten_items(final_result)
        if all_items.size < exp[:min_items]
          case_errors << "expected >= #{exp[:min_items]} items, got #{all_items.size}"
        end

        # Cross-branch rejection tracking
        totals[:expected_cross_branch_rejections] += exp[:expected_rejected_sources]
        actual_rej = final_result["rejected_sources"].size
        totals[:actual_cross_branch_rejections] += actual_rej
        case_errors << "expected #{exp[:expected_rejected_sources]} rejected sources, got #{actual_rej}" if actual_rej != exp[:expected_rejected_sources]

        Array(exp[:must_not_contain]).each do |forbidden|
          if all_items.any? { |it| it["name"].casecmp(forbidden).zero? }
            totals[:wrong_merges] += 1
            case_errors << "forbidden wrong-branch item leaked: #{forbidden}"
          end
        end

        # Abstention tracking
        totals[:expected_abstentions] += exp[:expected_conflicts]
        actual_conf = final_result["conflicts"].size
        totals[:actual_abstentions] += actual_conf
        case_errors << "expected #{exp[:expected_conflicts]} conflicts, got #{actual_conf}" if actual_conf != exp[:expected_conflicts]

        Array(exp[:must_abstain_items]).each do |dish|
          item = all_items.find { |it| it["name"].casecmp(dish).zero? }
          if !item || item["price_status"] != "abstained_conflict" || !item["price"].nil?
            totals[:wrong_prices] += 1
            case_errors << "failed to abstain on conflicting dish #{dish}"
          end
        end

        # Exact expected prices check (dine_in & delivery_doordash)
        (exp[:expected_item_prices] || {}).each do |norm_name, ctx_prices|
          item = all_items.find { |it| normalize_dish(it["name"]) == norm_name }
          if item.nil?
            totals[:wrong_prices] += 1
            case_errors << "missing expected dish #{norm_name}"
            next
          end

          ctx_prices.each do |ctx, expected_val|
            actual_val = item.dig("prices_by_context", ctx.to_s, "price")
            if actual_val.nil? || (actual_val - expected_val).abs > 0.01
              totals[:wrong_prices] += 1
              case_errors << "price mismatch for #{norm_name}[#{ctx}]: expected #{expected_val}, got #{actual_val.inspect}"
            end
          end
        end

        # Partial refresh verification
        if exp[:expected_stale_preserved]
          stale_count = final_result.dig("refresh_metadata", "stale_items_preserved").to_i
          price_chg = final_result.dig("refresh_metadata", "price_changes").size
          totals[:verified_price_changes_tracked] += price_chg
          if stale_count == exp[:expected_stale_preserved] && price_chg == exp[:expected_price_changes]
            totals[:partial_refresh_preserved_ok] += 1
          else
            case_errors << "partial refresh mismatch (stale=#{stale_count}, price_changes=#{price_chg})"
          end
        end

        # Collect synthetic fixture markup deltas (NOT live market observations)
        Array(final_result.dig("delivery_markup_summary", "samples")).each do |sample|
          synthetic_markups << sample["markup_pct"] if sample["markup_pct"]
        end

        passed = case_errors.empty?
        totals[:cases_passed] += 1 if passed

        per_case << {
          id: tc[:id],
          google_place_id: tc[:place]["google_place_id"],
          restaurant: tc[:place]["name"],
          category: tc[:category],
          fixture_origin: tc[:fixture_origin],
          passed: passed,
          menu_status: final_result["menu_status"],
          item_count: all_items.size,
          rejected_sources: actual_rej,
          conflicts_abstained: actual_conf,
          synthetic_delivery_markup_pct: final_result.dig("delivery_markup_summary", "avg_markup_pct"),
          stale_preserved: final_result.dig("refresh_metadata", "stale_items_preserved"),
          errors: case_errors
        }
      end

      summary = totals.merge(
        pass_rate_pct: pct(totals[:cases_passed], totals[:restaurants_evaluated]),
        cross_branch_rejection_rate_pct: pct(totals[:actual_cross_branch_rejections], totals[:expected_cross_branch_rejections]),
        abstention_rate_pct: pct(totals[:actual_abstentions], totals[:expected_abstentions]),
        partial_refresh_pass_rate_pct: pct(totals[:partial_refresh_preserved_ok], totals[:partial_refresh_cases]),
        synthetic_markup_pairs_measured: synthetic_markups.size,
        synthetic_fixture_markup_avg_pct: synthetic_markups.empty? ? nil : (synthetic_markups.sum / synthetic_markups.size).round(1),
        synthetic_fixture_markup_min_pct: synthetic_markups.min&.round(1),
        synthetic_fixture_markup_max_pct: synthetic_markups.max&.round(1),
        data_provenance_note: "1 case uses real downloaded Via Carota HTML with synthetic third-party overlays; 27 cases are synthetic fixtures. Delivery markup deltas are synthetic test inputs, not live market measurements."
      )

      { summary: summary, cases: per_case }
    end

    def self.pct(num, den)
      return 0.0 if den.to_i <= 0

      ((num.to_f / den.to_f) * 100.0).round(1)
    end

    def self.flatten_items(reconciled)
      Array(reconciled["menus"]).flat_map do |m|
        Array(m["categories"]).flat_map { |c| Array(c["items"]) }
      end
    end

    def self.normalize_dish(name)
      name.to_s.downcase.gsub(/[’'`]/, "").gsub(/[^a-z0-9 ]/, " ").gsub(/\s+/, " ").strip
    end
  end
end
