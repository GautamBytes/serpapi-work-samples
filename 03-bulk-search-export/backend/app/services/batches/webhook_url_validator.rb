# frozen_string_literal: true

require "ipaddr"
require "resolv"
require "uri"

module Batches
  # Strict fail-closed outbound webhook destination validator defending against SSRF & DNS rebinding:
  # - HTTPS only (rejects http://, file://, gopher://, javascript:, etc.)
  # - No embedded credentials (user:pass@host)
  # - Rejects localhost, .local, .internal, and all private/loopback/link-local/metadata IP ranges
  # - FAILS CLOSED if DNS resolution errors or returns no usable public IP
  # - Returns a ValidatedDestination carrying the resolved IP for Net::HTTP#ipaddr= pinning
  class WebhookUrlValidator
    ValidatedDestination = Struct.new(:url, :uri, :host, :port, :resolved_ip, keyword_init: true)

    BLOCKED_HOSTNAMES = %w[localhost localhost.localdomain ip6-localhost metadata.google.internal].freeze
    BLOCKED_SUFFIXES = %w[.local .internal .localhost .home.arpa].freeze
    BLOCKED_CIDRS = [
      IPAddr.new("0.0.0.0/8"),
      IPAddr.new("10.0.0.0/8"),
      IPAddr.new("100.64.0.0/10"),
      IPAddr.new("127.0.0.0/8"),
      IPAddr.new("169.254.0.0/16"),
      IPAddr.new("172.16.0.0/12"),
      IPAddr.new("192.168.0.0/16"),
      IPAddr.new("224.0.0.0/4"),
      IPAddr.new("240.0.0.0/4"),
      IPAddr.new("::/128"),
      IPAddr.new("::1/128"),
      IPAddr.new("fc00::/7"),
      IPAddr.new("fe80::/10"),
      IPAddr.new("ff00::/8")
    ].freeze

    class << self
      attr_accessor :default_resolver
    end

    def self.validate!(url, resolver: default_resolver || Resolv)
      resolve_and_validate!(url, resolver: resolver).url
    end

    def self.resolve_and_validate!(url, resolver: default_resolver || Resolv)
      raw = url.to_s.strip
      raise ValidationError, "Webhook URL cannot be blank" if raw.empty?

      uri = URI.parse(raw)
      raise ValidationError, "Webhook URL must use https://" unless uri.is_a?(URI::HTTPS)
      raise ValidationError, "Webhook URL must not include userinfo credentials" if uri.userinfo.present?

      host = uri.host.to_s.downcase.chomp(".")
      raise ValidationError, "Webhook URL must include a valid host" if host.empty?
      raise ValidationError, "Webhook host '#{host}' is forbidden" if blocked_hostname?(host)

      if (literal_ip = parse_ip(host))
        ensure_public_ip!(literal_ip, host)
        return ValidatedDestination.new(
          url: raw,
          uri: uri,
          host: host,
          port: uri.port,
          resolved_ip: literal_ip.to_s
        )
      end

      resolved_ips = resolve_host_ips!(host, resolver)
      raise ValidationError, "Webhook host '#{host}' did not resolve to any usable public IP address" if resolved_ips.empty?

      resolved_ips.each { |ip| ensure_public_ip!(ip, host) }
      ValidatedDestination.new(
        url: raw,
        uri: uri,
        host: uri.host,
        port: uri.port,
        resolved_ip: resolved_ips.first.to_s
      )
    rescue URI::InvalidURIError => e
      raise ValidationError, "Invalid webhook URL: #{e.message}"
    end

    def self.blocked_hostname?(host)
      BLOCKED_HOSTNAMES.include?(host) || BLOCKED_SUFFIXES.any? { |suffix| host.end_with?(suffix) }
    end

    def self.parse_ip(value)
      IPAddr.new(value.delete_prefix("[").delete_suffix("]"))
    rescue IPAddr::InvalidAddressError
      nil
    end

    def self.resolve_host_ips!(host, resolver)
      raise ValidationError, "DNS resolver is required to validate webhook host '#{host}'" unless resolver

      addresses = Array(resolver.getaddresses(host))
      addresses.filter_map { |addr| parse_ip(addr) }
    rescue Resolv::ResolvError, SocketError, Errno::EPERM => e
      raise ValidationError, "Webhook host '#{host}' failed DNS resolution: #{e.message}"
    end

    def self.ensure_public_ip!(ip, host)
      normalized = ip.ipv4_mapped? ? ip.native : ip
      if BLOCKED_CIDRS.any? { |cidr| cidr.include?(normalized) }
        raise ValidationError, "Webhook destination '#{host}' resolves to a restricted IP range (#{normalized})"
      end
    end
  end
end
