require "open3"

class ReviewsRoot
  NAME_SEGMENT = /[A-Za-z0-9][A-Za-z0-9._-]*/
  NAME_RE = /\A#{NAME_SEGMENT}\z/
  COMMITS_SUFFIX = "-commits"

  attr_reader :path

  def initialize(path: ENV.fetch("REVIEWS_ROOT"))
    @path = File.realpath(File.expand_path(path))
  end

  def projects
    Dir.glob(File.join(@path, "*", "project.yaml")).sort.flat_map do |yaml|
      name = File.basename(File.dirname(yaml))
      [project(name), (project(name + COMMITS_SUFFIX) if commit_split?(name))].compact
    end.uniq(&:name)
  end

  # commit_review projects list commit topics (c<sha>) as a separate <name>-commits project
  def project(name)
    return nil unless name =~ NAME_RE && !name.start_with?("_")

    if project_yaml?(name)
      Reviews::Project.new(root: self, name: name, commits: commit_split?(name) ? false : nil)
    elsif name.end_with?(COMMITS_SUFFIX) && commit_split?(base = name.delete_suffix(COMMITS_SUFFIX))
      Reviews::Project.new(root: self, name: name, dir_name: base, commits: true)
    end
  end

  def project_name_for(dir_name, topic)
    commit_split?(dir_name) && topic.match?(Reviews::Project::COMMIT_TOPIC) ? dir_name + COMMITS_SUFFIX : dir_name
  end

  def git_head
    out, status = git("rev-parse", "HEAD")
    status.success? ? out.strip : nil
  end

  def git(*args)
    out, err, status = Open3.capture3("git", "-C", @path, *args)
    Rails.logger.debug("git #{args.first}: #{err.strip}") unless err.empty?
    [out, status]
  end

  private

  def project_yaml?(name) = File.file?(File.join(@path, name, "project.yaml"))

  def commit_split?(name)
    return false unless project_yaml?(name)

    cfg = YAML.safe_load_file(File.join(@path, name, "project.yaml"))
    cfg.is_a?(Hash) && cfg.key?("commit_review")
  rescue Psych::Exception, SystemCallError
    false
  end
end
