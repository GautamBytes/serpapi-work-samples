# frozen_string_literal: true

require "json"
require "net/http"
require "openssl"
require "timeout"
require "uri"

module Batches
  # Lease-claimed, SSRF-safe HMAC-SHA256 webhook dispatcher.
  # Delivery semantics:
  # - Single active sender (no overlapping sends): each WebhookDelivery is atomically
  #   claimed via a worker-scoped lease (`status='sending'`, `claim_worker_id`,
  #   `claim_lease_expires_at`), and the ENTIRE outbound operation (DNS resolution +
  #   TCP connect + TLS handshake + HTTP write + full response read) is bounded by a
  #   hard total-send deadline strictly shorter than the claim lease (with safety margin).
  #   A slow request is aborted and its socket closed BEFORE the lease can expire.
  # - At-least-once across sender crashes or post-accept timeouts: if a receiver accepted
  #   the request just before the sender timed out or crashed before persisting `delivered`,
  #   recovery will redeliver using the SAME `X-SerpApi-Delivery-Id` so receivers can
  #   deduplicate idempotently.
  class WebhookDispatcher
    MAX_ATTEMPTS = 3
    DEFAULT_BACKOFF_BASE_SECONDS = 2
    DEFAULT_CLAIM_LEASE_SECONDS = 30
    DEFAULT_SEND_TIMEOUT_SECONDS = 15
    DEFAULT_LEASE_SAFETY_MARGIN_SECONDS = 5

    class SendDeadlineExceeded < StandardError; end

    def initialize(
      http_sender: nil,
      sleeper: nil,
      backoff_base_seconds: DEFAULT_BACKOFF_BASE_SECONDS,
      claim_lease_seconds: DEFAULT_CLAIM_LEASE_SECONDS,
      send_timeout_seconds: nil,
      clock: -> { Time.current },
      resolver: nil,
      worker_id: nil,
      before_send: nil
    )
      @http_sender = http_sender || method(:default_http_post)
      @sleeper = sleeper || Kernel.method(:sleep)
      @backoff_base_seconds = backoff_base_seconds
      @claim_lease_seconds = claim_lease_seconds.to_f
      @lease_safety_margin = [@claim_lease_seconds * 0.25, DEFAULT_LEASE_SAFETY_MARGIN_SECONDS].min
      max_safe_send = [@claim_lease_seconds - @lease_safety_margin, 0.01].max
      requested_timeout = send_timeout_seconds ? send_timeout_seconds.to_f : [DEFAULT_SEND_TIMEOUT_SECONDS, max_safe_send].min
      if requested_timeout >= @claim_lease_seconds
        raise ArgumentError, "send_timeout_seconds (#{requested_timeout}s) must be strictly shorter than claim_lease_seconds (#{@claim_lease_seconds}s)"
      end

      @send_timeout_seconds = [requested_timeout, max_safe_send].min
      @clock = clock
      @resolver = resolver || WebhookUrlValidator.default_resolver || Resolv
      @worker_id = worker_id || "wh_worker_#{SecureRandom.hex(6)}"
      @before_send = before_send
    end

    def self.sign(payload_json, secret)
      "sha256=#{OpenSSL::HMAC.hexdigest('SHA256', secret.to_s, payload_json.to_s)}"
    end

    # Atomically claims completion notification AND persists the pending
    # WebhookDelivery + audit record inside a single DB transaction so a crash
    # after claiming can never lose the notification. If already enqueued, returns
    # any recoverable (`pending`, `retrying`, or `sending`) delivery for this batch.
    def enqueue_batch_completion!(batch)
      return nil if batch.webhook_url.blank?

      WebhookUrlValidator.resolve_and_validate!(batch.webhook_url, resolver: @resolver)

      delivery = nil
      ActiveRecord::Base.transaction do
        now = @clock.call
        claimed = Batch.where(id: batch.id, completion_notified_at: nil).update_all(
          completion_notified_at: now,
          updated_at: now
        )

        if claimed == 1
          batch.reload
          event_type = batch.status == "completed" ? "batch.completed" : "batch.completed_with_issues"
          payload = {
            event: event_type,
            batch_id: batch.public_id,
            name: batch.name,
            status: batch.status,
            counts: batch.summary_counts,
            export_paths: {
              csv: "/api/v1/batches/#{batch.public_id}/export?format=csv",
              jsonl: "/api/v1/batches/#{batch.public_id}/export?format=jsonl"
            },
            timestamp: now.iso8601
          }
          payload_json = payload.to_json
          signature = self.class.sign(payload_json, batch.webhook_secret)

          delivery = batch.webhook_deliveries.create!(
            event_type: event_type,
            target_url: batch.webhook_url,
            payload_json: payload_json,
            signature_header: signature,
            status: "pending"
          )

          batch.record_audit!(
            "batch_completion_enqueued",
            { delivery_id: delivery.id, event_type: event_type }
          )
        else
          delivery = batch.webhook_deliveries
                          .where(status: WebhookDelivery::RECOVERABLE_STATUSES)
                          .order(:id)
                          .first
        end
      end

      delivery
    end

    def deliver_existing!(delivery, max_run_attempts: nil)
      return nil unless delivery

      attempt_delivery!(delivery, max_run_attempts: max_run_attempts)
    end

    def deliver_batch_completion!(batch)
      delivery = enqueue_batch_completion!(batch)
      return nil unless delivery

      deliver_existing!(delivery)
    end

    # Replays an existing delivery while preserving its delivery ID.
    # Will not preempt another active sender holding an unexpired `sending` lease.
    def replay!(delivery)
      WebhookUrlValidator.resolve_and_validate!(delivery.target_url, resolver: @resolver)

      now = @clock.call
      reset = WebhookDelivery.where(id: delivery.id)
                             .where("status != 'sending' OR claim_lease_expires_at IS NULL OR claim_lease_expires_at <= ?", now)
                             .update_all(
                               status: "pending",
                               claim_worker_id: nil,
                               claim_lease_expires_at: nil,
                               last_error: nil,
                               next_retry_at: nil,
                               updated_at: now
                             )
      return delivery.reload if reset.zero?

      attempt_delivery!(delivery.reload, max_run_attempts: MAX_ATTEMPTS)
    end

    private

    def claim_delivery!(delivery, now: @clock.call)
      claimed = WebhookDelivery.where(id: delivery.id)
                               .where(
                                 "(status = 'pending') OR " \
                                 "(status = 'retrying' AND (next_retry_at IS NULL OR next_retry_at <= :now)) OR " \
                                 "(status = 'sending' AND (claim_lease_expires_at IS NULL OR claim_lease_expires_at <= :now))",
                                 now: now
                               )
                               .update_all(
                                 status: "sending",
                                 claim_worker_id: @worker_id,
                                 claim_lease_expires_at: now + @claim_lease_seconds,
                                 updated_at: now
                               )
      claimed == 1
    end

    def attempt_delivery!(delivery, max_run_attempts: nil)
      delivery.reload
      remaining_budget = max_run_attempts || [MAX_ATTEMPTS - delivery.attempts, 1].max
      waited_until = nil

      remaining_budget.times do |run_idx|
        claim_time = waited_until ? [@clock.call, waited_until].max : @clock.call
        return delivery.reload unless claim_delivery!(delivery, now: claim_time)

        delivery.reload
        @before_send&.call(delivery)

        attempt_number = delivery.attempts + 1
        code, err = send_once(delivery)
        return delivery.reload if code == :ownership_lost

        now = waited_until ? [@clock.call, waited_until].max : @clock.call

        if code && code >= 200 && code < 300
          updated = fenced_update_delivery!(
            delivery,
            now: now,
            attrs: {
              status: "delivered",
              attempts: attempt_number,
              last_http_status: code,
              last_error: nil,
              delivered_at: now,
              next_retry_at: nil,
              claim_worker_id: nil,
              claim_lease_expires_at: nil,
              updated_at: now
            }
          )
          if updated
            delivery.batch.record_audit!(
              "webhook_delivered",
              { delivery_id: delivery.id, http_status: code, attempts: attempt_number }
            )
          end
          return delivery.reload
        end

        # Dead-letter only when total attempts reach MAX_ATTEMPTS (or when replay exhausts its run budget).
        final_attempt = (attempt_number >= MAX_ATTEMPTS) && (run_idx == remaining_budget - 1)
        backoff_seconds = @backoff_base_seconds * (2**run_idx)
        next_retry_at = final_attempt ? nil : now + backoff_seconds

        updated = fenced_update_delivery!(
          delivery,
          now: now,
          attrs: {
            status: final_attempt ? "dead_letter" : "retrying",
            attempts: attempt_number,
            last_http_status: code,
            last_error: err || "HTTP #{code}",
            next_retry_at: next_retry_at,
            claim_worker_id: nil,
            claim_lease_expires_at: nil,
            updated_at: now
          }
        )
        return delivery.reload unless updated

        if final_attempt
          delivery.batch.record_audit!(
            "webhook_dead_lettered",
            { delivery_id: delivery.id, attempts: attempt_number, last_error: err || "HTTP #{code}" }
          )
        elsif run_idx < remaining_budget - 1
          @sleeper.call(backoff_seconds)
          waited_until = next_retry_at
        end
      end

      delivery.reload
    end

    def fenced_update_delivery!(delivery, now:, attrs:)
      WebhookDelivery.where(id: delivery.id, status: "sending", claim_worker_id: @worker_id)
                     .where("claim_lease_expires_at > ?", now)
                     .update_all(attrs) == 1
    end

    def send_once(delivery)
      # Immediately before starting DNS/HTTP, re-verify persisted ownership & remaining lease.
      current = WebhookDelivery.find_by(id: delivery.id)
      now = @clock.call
      unless current &&
             current.status == "sending" &&
             current.claim_worker_id == @worker_id &&
             current.claim_lease_expires_at.present? &&
             current.claim_lease_expires_at > now
        return [:ownership_lost, nil]
      end

      remaining_lease = current.claim_lease_expires_at - now
      deadline = [@send_timeout_seconds, remaining_lease - @lease_safety_margin].min
      if deadline <= 0
        return [nil, "#{SendDeadlineExceeded}: remaining claim lease budget exhausted (#{remaining_lease.round(2)}s left)"]
      end

      Timeout.timeout(deadline, SendDeadlineExceeded) do
        destination = WebhookUrlValidator.resolve_and_validate!(current.target_url, resolver: @resolver)
        headers = {
          "Content-Type" => "application/json",
          "X-SerpApi-Event" => current.event_type,
          "X-SerpApi-Signature" => current.signature_header,
          "X-SerpApi-Delivery-Id" => current.id.to_s
        }

        if @http_sender.arity == 5 || @http_sender.arity < -4
          @http_sender.call(destination.url, current.payload_json, headers, destination, deadline)
        elsif @http_sender.arity == 4 || @http_sender.arity == -4
          @http_sender.call(destination.url, current.payload_json, headers, destination)
        else
          @http_sender.call(destination.url, current.payload_json, headers)
        end
      end
    rescue SendDeadlineExceeded => e
      [nil, "#{SendDeadlineExceeded}: outbound webhook exceeded total deadline of #{deadline.round(2)}s (#{e.message})"]
    rescue StandardError => e
      [nil, "#{e.class}: #{e.message}"]
    end

    def default_http_post(_url, body, headers, destination, deadline)
      http = Net::HTTP.new(destination.host, destination.port)
      http.ipaddr = destination.resolved_ip
      http.use_ssl = true
      http.verify_mode = OpenSSL::SSL::VERIFY_PEER
      http.open_timeout = [5, deadline].min
      http.read_timeout = [10, deadline].min
      http.max_retries = 0

      req = Net::HTTP::Post.new(destination.uri.request_uri)
      headers.each { |k, v| req[k] = v }
      req.body = body

      res = http.request(req)
      [res.code.to_i, res.code.to_i >= 400 ? res.body.to_s.slice(0, 200) : nil]
    ensure
      http.finish if http&.started?
    end
  end
end
