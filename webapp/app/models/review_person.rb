class ReviewPerson < ApplicationRecord
  ROLES = %w[author participant].freeze

  belongs_to :review_version

  def self.key(str)
    str&.unicode_normalize(:nfkd)&.gsub(/\p{Mn}/, "")&.downcase
  end

  def self.matching(q)
    k = key(q.to_s.strip)
    return none if k.blank?

    pat = "%#{sanitize_sql_like(k)}%"
    where("name_key LIKE :p ESCAPE '\\' OR email_key LIKE :p ESCAPE '\\'", p: pat)
  end
end
