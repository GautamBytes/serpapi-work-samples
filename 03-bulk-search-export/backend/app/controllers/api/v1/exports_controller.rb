# frozen_string_literal: true

module Api
  module V1
    class ExportsController < ApplicationController
      def show
        batch = find_authorized_batch!(params[:public_id])
        format = params[:format].to_s.downcase == "jsonl" ? "jsonl" : "csv"

        paginator = Exports::CursorPaginator.new(
          scope: batch.batch_rows,
          filters: params.permit(:status, :engine, :q, :location, :created_after, :created_before).to_h
        )
        filtered = paginator.filtered_scope
        streamer = Exports::Streamer.new(scope: filtered, format: format)

        headers["Content-Type"] = streamer.content_type
        headers["Content-Disposition"] = %(attachment; filename="#{batch.public_id}.#{streamer.file_extension}")
        headers["X-Export-Format"] = format
        headers["X-Total-Rows"] = filtered.count.to_s
        headers["Cache-Control"] = "no-store"

        self.response_body = streamer.each_chunk
      end
    end
  end
end
