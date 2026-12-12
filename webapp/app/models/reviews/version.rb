module Reviews
  class Version
    attr_reader :topic, :number

    def initialize(topic:, number:)
      @topic = topic
      @number = number
    end

    def dir = File.join(topic.dir, "v#{number}")
    def relpath = dir.delete_prefix(topic.project.root.path + "/")
    def project_name = topic.project.name
    def topic_name = topic.name

    def metadata
      @metadata ||= begin
        JSON.parse(File.read(File.join(dir, "metadata.json")))
      rescue Errno::ENOENT, Errno::ENOTDIR, JSON::ParserError
        {}
      end
    end

    def finding_counts
      @finding_counts ||= begin
        JSON.parse(File.read(File.join(dir, "findings.json")))
      rescue Errno::ENOENT, Errno::ENOTDIR, JSON::ParserError
        {}
      end
    end

    # {agent => {"reported", "unique", "post", "withdrawn"}} for known agents, NAMES order
    def credits
      c = finding_counts["credits"]
      return {} unless c.is_a?(Hash)

      AgentCredit::AGENTS.filter_map { |a| [a, c[a]] if c[a].is_a?(Hash) }.to_h
    end

    def credited_findings
      Array(finding_counts["findings"]).select { |f| f.is_a?(Hash) && f["title"].is_a?(String) }
    end

    def usage
      @usage ||= begin
        data = JSON.parse(File.read(File.join(dir, "usage.json")))
        data.is_a?(Hash) ? data : {}
      rescue Errno::ENOENT, Errno::ENOTDIR, JSON::ParserError
        {}
      end
    end

    def files
      Dir.glob(File.join(dir, "**", "*"))
         .select { |p| File.file?(p) && !File.symlink?(p) }
         .sort
         .map { |p| FindingsFile.new(version: self, abspath: p) }
    end

    def display_files
      files.reject(&:internal?)
    end

    DESIGN_VERDICT_RE = /^\*\*Design verdict:\*\*\s*[*_]*([A-Z][A-Z_]+)/

    def design_verdict
      return @design_verdict if defined?(@design_verdict)

      head = File.read(File.join(dir, "05-summary.md"), 8192, encoding: Encoding::BINARY)
      @design_verdict = head&.match(DESIGN_VERDICT_RE)&.[](1)
    rescue SystemCallError
      @design_verdict = nil
    end

    Tab = Struct.new(:label, :relpath, :dir, :count, keyword_init: true)
    TAB_DIRS = %w[findings tests patches].freeze

    # top-level docs then subdirs, each dir tab opens its first file
    def tabs(fs = display_files)
      top, nested = fs.partition { |f| !f.relpath.include?("/") }
      docs = top.select { |f| (f.kind == "markdown" && f.relpath != "assessment.md") || f.relpath == "discussion.txt" }
      docs = docs.sort_by { |f| [f.relpath.include?("summary") ? 0 : 1, f.relpath == "discussion.txt" ? 1 : 0, f.relpath] }
      dirs = nested.group_by { |f| f.relpath.split("/").first }
                   .sort_by { |d, _| [TAB_DIRS.index(d) || TAB_DIRS.size, d] }
      docs.map { |f| Tab.new(label: tab_label(f.relpath), relpath: f.relpath) } +
        dirs.map { |d, list| Tab.new(label: d.capitalize, relpath: list.first.relpath, dir: d, count: list.size) }
    end

    def default_file
      fs = display_files
      fs.find { |f| File.basename(f.relpath, ".*").downcase.include?("summary") } ||
        fs.find { |f| File.basename(f.relpath, ".*").downcase.include?("overview") } ||
        fs.find { |f| f.kind == "markdown" } ||
        fs.first
    end

    def file(relpath)
      base = File.realpath(dir)
      abs = File.realpath(File.join(base, relpath))
      return nil unless abs.start_with?(base + File::SEPARATOR)

      File.file?(abs) ? FindingsFile.new(version: self, abspath: abs) : nil
    rescue Errno::ENOENT, Errno::EACCES, Errno::ELOOP, ArgumentError
      nil
    end

    private

    def tab_label(relpath)
      File.basename(relpath, ".*").sub(/\A\d+-/, "").tr("-_", "  ").capitalize
    end
  end
end
