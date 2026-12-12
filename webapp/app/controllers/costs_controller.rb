class CostsController < ApplicationController
  def index
    return head(:not_found) unless show_cost?

    scope = ReviewVersion.all
    scope = scope.where(project: params[:project]) if params[:project].present?
    scope = scope.where(route: params[:route]) if params[:route].present?
    @est = params[:cost] == "est"
    @stats = CostStats.new(scope, column: @est ? "est_cost_usd" : "cost_usd")
    @projects = ReviewVersion.distinct.order(:project).pluck(:project)
    @routes = ReviewVersion.where.not(route: nil).distinct.order(:route).pluck(:route)
  end
end
