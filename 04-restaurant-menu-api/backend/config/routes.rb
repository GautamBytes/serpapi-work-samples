# frozen_string_literal: true

Rails.application.routes.draw do
  get "/health", to: "health#show"

  namespace :api do
    namespace :v1 do
      get "places", to: "menus#index"
      get "menus/:place_id", to: "menus#show"
      post "menus/:place_id/refresh", to: "menus#refresh"
      post "menus/parse_kg_html", to: "menus#parse_kg_html"
      get "benchmark", to: "benchmark#show"
    end
  end

  match "/api", to: "spa#api_not_found", via: :all
  match "/api/*path", to: "spa#api_not_found", via: :all

  get "*path", to: "spa#index", constraints: ->(req) { !req.path.match?(%r{\A/(api|health|assets)(/|\z)}) }
  root to: "spa#index"
end
