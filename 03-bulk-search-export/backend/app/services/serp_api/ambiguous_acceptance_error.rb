# frozen_string_literal: true

module SerpApi
  # Raised when a submission failed AFTER the request may have reached SerpApi
  # (read timeout, premature socket EOF/reset, 504 gateway timeout, or truncated body).
  # Callers MUST NOT auto-retry without operator verification or a server idempotency key.
  class AmbiguousAcceptanceError < Error; end
end
