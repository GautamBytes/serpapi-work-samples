# frozen_string_literal: true

module Security
  # Trusted token -> (owner_id, role) identity binding for Bulk Search & Export API.
  # Security invariants:
  # - Caller-supplied headers (X-Owner-Id, X-Operator-Role) can NEVER grant or switch owner/role.
  # - Identities come strictly from server-configured env vars:
  #     * BULK_AUTH_IDENTITIES="token1:tenant_a:operator,token2:tenant_b:operator,token3:tenant_a:viewer"
  #     * BULK_API_TOKEN (bound to BULK_OPERATOR_OWNER_ID || "operator", role "operator")
  #     * BULK_VIEWER_TOKEN (bound to BULK_VIEWER_OWNER_ID || BULK_OPERATOR_OWNER_ID || "operator", role "viewer")
  # - When no server tokens are configured, token-free simulator access is permitted ONLY from
  #   local loopback (127.0.0.1 / ::1) as an unauthenticated local_operator principal, which is
  #   blocked from spending any server-configured ENV["SERPAPI_API_KEY"] in live mode.
  class AccessControl
    Principal = Struct.new(:owner_id, :role, :authenticated, keyword_init: true)

    LOCAL_REMOTE_IPS = %w[127.0.0.1 ::1 localhost].freeze
    VALID_ROLES = %w[operator viewer].freeze

    class UnauthorizedError < StandardError; end
    class ForbiddenError < StandardError; end

    def self.authenticate!(request)
      identities = configured_identities
      provided = extract_bearer_or_header_token(request)

      if identities.any?
        if provided.empty?
          if public_simulator_demo_enabled?
            return Principal.new(owner_id: "public_demo", role: "operator", authenticated: false)
          end

          raise UnauthorizedError, "Missing API authentication token"
        end

        matched = identities.find { |entry| secure_match?(provided, entry[:token]) }
        raise UnauthorizedError, "Invalid API authentication token" unless matched

        return Principal.new(
          owner_id: matched[:owner_id],
          role: matched[:role],
          authenticated: true
        )
      end

      if public_simulator_demo_enabled?
        return Principal.new(owner_id: "public_demo", role: "operator", authenticated: false)
      end

      # Token-free local simulator mode: strictly loopback-only, fixed principal
      unless local_request?(request)
        raise UnauthorizedError, "Authentication token required for non-local requests"
      end

      Principal.new(owner_id: "local_operator", role: "operator", authenticated: false)
    end

    def self.authorize_batch_access!(principal, batch)
      return if batch.owner_id == principal.owner_id

      raise ForbiddenError, "Access denied: batch #{batch.public_id} belongs to another owner"
    end

    def self.authorize_operator!(principal, action_name)
      return if principal.role == "operator"

      raise ForbiddenError, "Operator role required for #{action_name}"
    end

    def self.authorize_live_server_key!(principal, caller_supplied_key:)
      if public_simulator_demo_enabled? && !principal.authenticated
        raise UnauthorizedError, "App authentication is required for live mode when PUBLIC_SIMULATOR_DEMO is enabled"
      end
      return if caller_supplied_key.present?
      return if principal.authenticated

      raise UnauthorizedError, "App authentication is required before live mode can spend a server SERPAPI_API_KEY"
    end

    def self.public_simulator_demo_enabled?
      ENV["PUBLIC_SIMULATOR_DEMO"] == "true"
    end

    def self.configured_identities
      entries = []

      raw_multi = ENV["BULK_AUTH_IDENTITIES"].to_s.strip
      unless raw_multi.empty?
        raw_multi.split(",").each do |spec|
          token, owner_id, role = spec.strip.split(":", 3)
          next if token.to_s.empty? || owner_id.to_s.empty?

          normalized_role = VALID_ROLES.include?(role.to_s) ? role.to_s : "viewer"
          entries << { token: token, owner_id: owner_id, role: normalized_role }
        end
      end

      operator_token = ENV["BULK_API_TOKEN"].to_s
      operator_owner = ENV["BULK_OPERATOR_OWNER_ID"].presence || "operator"
      unless operator_token.empty?
        entries << { token: operator_token, owner_id: operator_owner, role: "operator" }
      end

      viewer_token = ENV["BULK_VIEWER_TOKEN"].to_s
      viewer_owner = ENV["BULK_VIEWER_OWNER_ID"].presence || operator_owner
      unless viewer_token.empty?
        entries << { token: viewer_token, owner_id: viewer_owner, role: "viewer" }
      end

      entries
    end

    def self.local_request?(request)
      remote = request.remote_ip.to_s
      remote.empty? || LOCAL_REMOTE_IPS.include?(remote)
    end

    def self.extract_bearer_or_header_token(request)
      auth = request.headers["Authorization"].to_s
      return auth.sub(/\ABearer\s+/i, "").strip if auth.match?(/\ABearer\s+/i)

      request.headers["X-Api-Token"].to_s.strip
    end

    def self.secure_match?(a, b)
      return false if a.empty? || b.empty? || a.bytesize != b.bytesize

      ActiveSupport::SecurityUtils.secure_compare(a, b)
    end
  end
end
