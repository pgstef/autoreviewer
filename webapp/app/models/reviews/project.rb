module Reviews
  class Project
    COMMIT_TOPIC = /\Ac\h+\z/

    attr_reader :root, :name, :dir_name

    # commits: nil no split, false patch side, true commit side
    def initialize(root:, name:, dir_name: name, commits: nil)
      @root = root
      @name = name
      @dir_name = dir_name
      @commits = commits
    end

    def findings_dir = File.join(root.path, dir_name, "findings")

    def topics
      return [] unless Dir.exist?(findings_dir)

      Dir.children(findings_dir).sort.filter_map { |t| topic(t) }
    end

    def topic(topic_name)
      return nil unless topic_name =~ ReviewsRoot::NAME_RE
      return nil unless @commits.nil? || topic_name.match?(COMMIT_TOPIC) == @commits

      dir = File.join(findings_dir, topic_name)
      Dir.exist?(dir) ? Topic.new(project: self, name: topic_name) : nil
    end
  end
end
