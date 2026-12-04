# frozen_string_literal: true

module Api
  module V1
    class WebhooksController < ApplicationController
      def index
        batch = find_authorized_batch!(params[:public_id])
        deliveries = batch.webhook_deliveries.order(created_at: :desc)
        render json: { webhook_deliveries: deliveries.map(&:as_api_json) }
      end

      def replay
        Security::AccessControl.authorize_operator!(current_principal, "replay_webhook")
        delivery = WebhookDelivery.includes(:batch).find(params[:id])
        Security::AccessControl.authorize_batch_access!(current_principal, delivery.batch)
        updated = Batches::WebhookDispatcher.new.replay!(delivery)
        render json: { webhook_delivery: updated.as_api_json }
      end
    end
  end
end
