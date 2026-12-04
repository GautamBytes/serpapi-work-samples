# frozen_string_literal: true

module Api
  module V1
    class BatchRowsController < ApplicationController
      def index
        batch = find_authorized_batch!(params[:public_id])
        paginator = Exports::CursorPaginator.new(
          scope: batch.batch_rows,
          filters: filter_params
        )
        page = paginator.paginate(cursor: params[:cursor], limit: params[:limit])

        render json: {
          batch_id: batch.public_id,
          total_matching: page.total_matching,
          has_more: page.has_more,
          next_cursor: page.next_cursor,
          rows: page.items.map { |row| row.as_api_json(include_result: ActiveModel::Type::Boolean.new.cast(params[:include_result])) }
        }
      end

      def resolve
        Security::AccessControl.authorize_operator!(current_principal, "resolve_row")
        batch = find_authorized_batch!(params[:batch_public_id])
        row = batch.batch_rows.find_by!(caller_row_id: params[:caller_row_id])

        resolved = Batches::OperatorActions.new(batch: batch, row: row).resolve!(
          action: params[:resolution_action] || params[:action_type],
          search_id: params[:search_id],
          reason: params[:reason]
        )

        render json: {
          row: resolved.as_api_json,
          batch: batch.reload.as_summary_json
        }
      end

      private

      def filter_params
        params.permit(:status, :engine, :q, :location, :created_after, :created_before).to_h
      end
    end
  end
end
