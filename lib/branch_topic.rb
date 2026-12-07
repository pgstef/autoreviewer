# frozen_string_literal: true

# Maps a GitHub "<owner>:<branch>" spec to a review topic and back.
#
# A topic is a directory name, a tmux window name and a URL segment, so it
# cannot hold ':' or '/'. The topic is br-<owner>__<slug>, the slug being the
# branch name with every character outside [A-Za-z0-9._-] replaced by '-'.
# The slug is lossy ("feature/x" and "feature-x" share one), so the ingestion
# hook finds the real branch by listing the fork's branches and keeping those
# with the same slug (see bin/github-branch).
module BranchTopic
  PREFIX = 'br-'
  SEP = '__'
  # No doubled separator, so the first SEP of a topic always ends the owner.
  OWNER = /[A-Za-z0-9]+(?:[-_][A-Za-z0-9]+)*/
  SLUG = /[A-Za-z0-9._-]+/
  TOPIC_RE = /\A#{Regexp.escape(PREFIX)}(#{OWNER})#{SEP}(#{SLUG})\z/
  SPEC_RE = /\A(#{OWNER}):([^\s:~^?*\[\\]+)\z/

  module_function

  def slug(branch)
    branch.gsub(/[^A-Za-z0-9._-]/, '-')
  end

  # "pgstef:feature/x" -> "br-pgstef__feature-x"; nil when not a valid spec.
  def from_spec(spec)
    m = SPEC_RE.match(spec.to_s) or return nil
    branch = m[2]
    return nil if branch.start_with?('-', '/') || branch.end_with?('/') || branch.include?('..')

    "#{PREFIX}#{m[1]}#{SEP}#{slug(branch)}"
  end

  # "br-pgstef__feature-x" -> ["pgstef", "feature-x"]; nil when not a branch topic.
  def parse(topic)
    m = TOPIC_RE.match(topic.to_s) or return nil
    [m[1], m[2]]
  end

  # The branch names whose slug is the topic's.
  def candidates(slug, branches)
    branches.select { |b| slug(b) == slug }
  end
end
