module PeopleHelper
  SEARCH_MODES = {
    "author" => ["Search authors", "Search authors…"],
    "participant" => ["Search participants", "Search participants…"]
  }.freeze

  def search_label(mode) = SEARCH_MODES.fetch(mode, ["Search review titles"]).first

  def search_placeholder(mode) = SEARCH_MODES.fetch(mode, [nil, "Search titles…"]).last

  def author_names(meta)
    list = meta.is_a?(Hash) ? meta["authors"] : nil
    return [] unless list.is_a?(Array)
    list.filter_map do |a|
      next unless a.is_a?(Hash) && a["name"].is_a?(String)
      name = a["name"].include?("@") ? a["name"].split("@").first.to_s : a["name"]
      name.strip.presence
    end.uniq
  end
end
