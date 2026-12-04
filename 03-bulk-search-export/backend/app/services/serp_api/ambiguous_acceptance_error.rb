# frozen_string_literal: true

module SerpApi
  # Raised when a paid submit fails after the request may have reached SerpApi.
  class AmbiguousAcceptanceError < Error; end
end
