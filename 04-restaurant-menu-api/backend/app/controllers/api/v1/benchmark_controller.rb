# frozen_string_literal: true

module Api
  module V1
    class BenchmarkController < ApplicationController
      def show
        render json: Evaluation::BenchmarkRunner.run
      end
    end
  end
end
