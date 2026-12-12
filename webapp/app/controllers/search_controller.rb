class SearchController < ApplicationController
  MODES = { "author" => "author", "participant" => "participant", "text" => nil }.freeze
  MIN_PEOPLE_LEN = 3

  def index
    @q = params[:q].to_s.strip
    @mode = MODES.key?(params[:in]) ? params[:in] : "title"
    @text = @mode == "text"
    @people = MODES[@mode]
    return if @q.blank?

    if @text
      @hits = Document.search(@q)
    elsif @people
      @too_short = @q.length < MIN_PEOPLE_LEN
      return if @too_short

      ids = ReviewPerson.where(role: @people).matching(@q).select(:review_version_id)
      scope = if params[:versions] == "all"
        ReviewVersion.where(id: ids)
      else
        ReviewVersion.where("(project, topic) IN (SELECT project, topic FROM review_versions WHERE id IN (#{ids.to_sql}))")
      end
      @reviews = filtered_reviews(scope.newest_first)
    else
      like = ReviewVersion.arel_table[:title].matches("%#{ReviewVersion.sanitize_sql_like(@q)}%", "\\")
      @reviews = filtered_reviews(ReviewVersion.newest_first.where(like))
    end
  end
end
