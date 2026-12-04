# frozen_string_literal: true

Rails.application.routes.draw do
  get "/health", to: "health#show"

  namespace :api do
    namespace :v1 do
      get "account", to: "account#show"

      resources :batches, only: %i[index show create], param: :public_id do
        member do
          post :run
          post :simulate_crash_recovery
          get :rows, to: "batch_rows#index"
          get :export, to: "exports#show"
          get :webhooks, to: "webhooks#index"
          get :audit_events, to: "batches#audit_events"
        end
      end

      post "batches/:batch_public_id/rows/:caller_row_id/resolve", to: "batch_rows#resolve"
      post "webhooks/:id/replay", to: "webhooks#replay"
    end
  end

  match "/api", to: "spa#api_not_found", via: :all
  match "/api/*path", to: "spa#api_not_found", via: :all

  get "*path", to: "spa#index", constraints: ->(req) { !req.path.match?(%r{\A/(api|health|assets)(/|\z)}) }
  root to: "spa#index"
end
