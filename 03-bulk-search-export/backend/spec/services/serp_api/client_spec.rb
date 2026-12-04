# frozen_string_literal: true

require "rails_helper"

RSpec.describe SerpApi::Client do
  let(:client) { described_class.new(api_key: "test_key") }

  def stub_response(code:, body:, headers: {})
    resp = double("Net::HTTPResponse", code: code.to_s, body: body)
    allow(resp).to receive(:[]) { |k| headers[k] }
    resp
  end

  it "uses a default read timeout strictly greater than SerpApi's 90s server timeout (#59/#60)" do
    expect(described_class::DEFAULT_READ_TIMEOUT).to be > 90
  end

  it "classifies premature socket EOF / read timeout / HTTP 504 / truncated JSON on async submit as AmbiguousAcceptanceError (#62)" do
    allow(client).to receive(:perform_http_get).and_raise(EOFError, "end of file reached")
    expect { client.submit_async({ engine: "google", q: "test" }) }.to raise_error(SerpApi::AmbiguousAcceptanceError)

    allow(client).to receive(:perform_http_get).and_raise(Net::ReadTimeout)
    expect { client.submit_async({ engine: "google", q: "test" }) }.to raise_error(SerpApi::AmbiguousAcceptanceError)

    allow(client).to receive(:perform_http_get).and_return(stub_response(code: 504, body: "Gateway Timeout"))
    expect { client.submit_async({ engine: "google", q: "test" }) }.to raise_error(SerpApi::AmbiguousAcceptanceError)

    allow(client).to receive(:perform_http_get).and_return(stub_response(code: 200, body: '{"search_metadata":{"id":'))
    expect { client.submit_async({ engine: "google", q: "test" }) }.to raise_error(SerpApi::AmbiguousAcceptanceError)
  end

  it "classifies explicit HTTP 429 as RateLimitError, explicit pre-acceptance 503 as TransientServerError, generic 5xx as AmbiguousAcceptanceError, and 401 as ClientError" do
    allow(client).to receive(:perform_http_get).and_return(stub_response(code: 429, body: '{"error":"rate limit"}'))
    expect { client.submit_async({ engine: "google", q: "test" }) }.to raise_error(SerpApi::RateLimitError)

    allow(client).to receive(:perform_http_get).and_return(
      stub_response(code: 503, body: '{"error":"unavailable","accepted":false}', headers: { "X-SerpApi-Accepted" => "false" })
    )
    expect { client.submit_async({ engine: "google", q: "test" }) }.to raise_error(SerpApi::TransientServerError)

    [500, 502, 503, 504].each do |status_code|
      allow(client).to receive(:perform_http_get).and_return(stub_response(code: status_code, body: '{"error":"unavailable"}'))
      expect { client.submit_async({ engine: "google", q: "test" }) }.to raise_error(SerpApi::AmbiguousAcceptanceError)
    end

    allow(client).to receive(:perform_http_get).and_return(stub_response(code: 401, body: '{"error":"Invalid API key"}'))
    expect { client.submit_async({ engine: "google", q: "test" }) }.to raise_error(SerpApi::ClientError, /Invalid API key/)
  end

  it "treats transport errors on free Archive API reads as TransientServerError rather than AmbiguousAcceptanceError" do
    allow(client).to receive(:perform_http_get).and_raise(EOFError, "connection closed")
    expect { client.fetch_archive("search_123") }.to raise_error(SerpApi::TransientServerError)
  end
end
